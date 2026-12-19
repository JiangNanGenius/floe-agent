import Foundation
import SwiftUI
import Observation
import FloeExecution
import FloeTools

/// App-lifetime ownership keeps a terminal alive when its sheet is dismissed.
@MainActor
final class LocalTerminalStore {
    private let sessions: ShellSessionCenter
    private var owners: [String: LocalTerminalOwner] = [:]
    init(sessions: ShellSessionCenter) { self.sessions = sessions }
    func owner(workspaceID: UUID, root: URL, conversationID: UUID? = nil) -> LocalTerminalOwner {
        let key = workspaceID.uuidString + ":" + (conversationID?.uuidString ?? "project")
        if let owner = owners[key], owner.root == root { return owner }
        if let previous = owners[key] { Task { await previous.closeAllOwnedSessions() } }
        let owner = LocalTerminalOwner(root: root, sessions: sessions, conversationID: conversationID)
        owners[key] = owner
        return owner
    }
}

/// Poll cadence for the local terminal loop. One exchange already blocks up
/// to its `waitMs` server-side, so the loop only adds pacing when the guest
/// is quiet: no delay at all while input was sent or output arrived (echo and
/// sustained output then drain at transport speed), and a short bounded
/// backoff while idle. The previous fixed 150 ms sleep stacked on top of
/// every round trip, which made typing and output feel "toothpaste".
struct TerminalPollCadence: Sendable {
    private(set) var idleRounds = 0
    private(set) var inactiveRounds = 0

    /// Delay before the next exchange after one completes.
    mutating func delayAfterExchange(sentInput: Bool, bytesRead: Int) -> Duration {
        if sentInput || bytesRead > 0 {
            idleRounds = 0
            return .zero
        }
        idleRounds += 1
        return .milliseconds(min(10 * idleRounds, 100))
    }

    /// Delay while the guest is not alive. A still-opening/reconnecting owner
    /// is transiently *busy* and must re-check quickly so the first prompt is
    /// not delayed; a genuinely inactive owner (stopped, never opened, exited
    /// or disconnected) is *idle* and must not spin at the 50 Hz busy rate.
    /// Back off to the pre-cadence ~6.7 Hz (150 ms) idle period; the first
    /// rounds stay short so a manual start is still noticed promptly.
    mutating func delayWhileInactive(opening: Bool, exchangeInFlight: Bool) -> Duration {
        if opening || exchangeInFlight {
            inactiveRounds = 0
            return busyDelay
        }
        inactiveRounds += 1
        return .milliseconds(min(20 * inactiveRounds, 150))
    }

    /// Re-arm the inactive backoff whenever the guest is live again, so the
    /// next disconnect/still-start sequence begins with short re-checks.
    mutating func noteLive() { inactiveRounds = 0 }

    /// Delay when an exchange is still in flight (the loop is single-flight;
    /// this only smooths the re-check).
    var busyDelay: Duration { .milliseconds(20) }
}

@MainActor @Observable
final class LocalTerminalOwner: Identifiable {
    let id = UUID()
    let root: URL
    let acceleration: LocalLinuxAccelerationOwner
    private let conversationID: UUID?
    private let sessions: ShellSessionCenter
    private(set) var sessionID: String?
    private(set) var output = Data()
    private(set) var outputEnd = 0
    private(set) var outputGeneration = UUID()
    let presentation = TerminalPresentation()
    private(set) var status = String(localized: "terminal.status.not_started")
    private(set) var alive = false
    private(set) var opening = false
    private(set) var waitingForLinuxUpgrade = false
    /// Set when the Linux image is missing or fails qualification; drives the
    /// authoritative Linux component card (never shown for an installed or
    /// running guest).
    private(set) var missingImageID: String?
    private var token = CancellationToken()
    private var openingTask: Task<Void, Never>?
    private var openingGeneration = UUID()
    private var exchangeInFlight = false
    private var pendingInput = Data()
    private var columns = 80
    private var rows = 24

    init(root: URL, sessions: ShellSessionCenter, conversationID: UUID? = nil) {
        self.root = root; self.sessions = sessions; self.conversationID = conversationID
        self.acceleration = LocalLinuxAccelerationOwner(root: root, sessions: sessions, conversationID: conversationID)
    }

    /// Store eviction releases this owner's sessions, including launches
    /// still crossing open. Ordinary terminal close remains terminal-only.
    func closeAllOwnedSessions() async {
        acceleration.cancelQuery()
        await acceleration.stopBlender()
        await close()
    }

    func open() async {
        guard !alive else { return }
        if let openingTask { await openingTask.value; return }
        let generation = UUID()
        openingGeneration = generation
        opening = true
        waitingForLinuxUpgrade = false
        token = CancellationToken()
        let openingToken = token
        sessionID = nil
        // A brand-new shell never inherits bytes queued for an earlier session.
        // (Joining a live or already-opening session returns above and keeps them.)
        pendingInput.removeAll()
        output = Data()
        outputEnd = 0
        outputGeneration = UUID()
        missingImageID = nil
        status = String(localized: "terminal.status.starting")
        // Embedded/full-screen reconstruction cancels the view's .task.
        // Startup belongs to this persistent owner; a view only joins it.
        let task = Task { await self.performOpen(generation: generation, token: openingToken) }
        openingTask = task
        await task.value
    }

    private func residentImageFailure() async -> (imageID: String?, status: String) {
        do {
            return (try await FloePlatformServices.shared.activeLinuxImageID(),
                String(localized: "environment.backend.image_missing"))
        } catch {
            return ((error as? LinuxResidentImageResolutionError)?.recoverableImageID,
                error.localizedDescription)
        }
    }

    private func performOpen(generation: UUID, token: CancellationToken) async {
        defer {
            if openingGeneration == generation {
                openingTask = nil
                opening = false
                waitingForLinuxUpgrade = false
            }
        }
        do {
            let result: ShellOpenResult
            do {
                // Maintenance can cancel this attempt's lease independently of
                // the user's terminal. Closing the terminal still cancels both.
                result = try await openEmptyShell(token: token.derived())
            } catch let upgrade as LinuxGuestImageUpgradePending {
                // ShellSessionCenter.open released the previous environment lease
                // before throwing. The upgrade can now finish without waiting on us.
                guard openingGeneration == generation, !token.isCancelled, !Task.isCancelled else { return }
                waitingForLinuxUpgrade = true
                status = IDELanguageRunText.t("正在升级 Linux 环境…", "Upgrading Linux environment…")
                let services = FloePlatformServices.shared
                await services.waitForLinuxStartupUpgrade()
                guard openingGeneration == generation, !token.isCancelled, !Task.isCancelled else { return }
                let active = try? await services.linuxResidentImageSource.imageID(requireExistingDisk: true)
                guard openingGeneration == generation, !token.isCancelled, !Task.isCancelled else { return }
                guard active == upgrade.currentImageID else {
                    status = EnvironmentPackageJobs.shared.messages[FloePlatformServices.residentRecoveryJobID]
                        ?? IDELanguageRunText.t("升级未完成，请在执行环境中重试。", "Upgrade incomplete. Retry in Execution Environment.")
                    return
                }
                waitingForLinuxUpgrade = false
                status = String(localized: "terminal.status.starting")
                // Only reopen the empty interactive shell, with a fresh lease and
                // the original task/workspace. No previous command is replayed.
                result = try await openEmptyShell(token: token.derived())
            }
            guard openingGeneration == generation, !token.isCancelled, !Task.isCancelled else {
                await sessions.close(sessionID: result.sessionID, runID: id)
                return
            }
            sessionID = result.sessionID
            alive = result.alive
            status = alive ? String(localized: "terminal.status.running") : String(localized: "terminal.status.exited")
            append(result.terminalOutput ?? Data(result.initialOutput.utf8))
        } catch let error as LinuxGuestError {
            guard openingGeneration == generation, !token.isCancelled else { return }
            if case .imageNotQualified = error {
                let failure = await residentImageFailure()
                guard openingGeneration == generation, !token.isCancelled else { return }
                missingImageID = failure.imageID
                status = failure.status
            } else {
                status = String(describing: error)
            }
        } catch {
            guard openingGeneration == generation, !token.isCancelled else { return }
            status = error.localizedDescription
        }
    }

    private func openEmptyShell(token: CancellationToken) async throws -> ShellOpenResult {
        try await sessions.open(command: "", cwd: ".", environment: [:], columns: columns, rows: rows,
            runID: id, rootURL: root, cancellation: token, forTerminal: true, conversationID: conversationID)
    }

    /// The IDE embeds this view and expects a started shell; an already-live
    /// session is never restarted just because the panel was re-shown.
    func startIfNeeded() async {
        guard sessionID == nil else { return }
        await open()
    }

    func resetAndStart() async {
        await close()
        await open()
    }

    func pollWhileVisible() async {
        var cadence = TerminalPollCadence()
        while !Task.isCancelled {
            if alive, !exchangeInFlight {
                cadence.noteLive()
                let input = pendingInput
                pendingInput.removeAll(keepingCapacity: true)
                if input.isEmpty {
                    let bytesRead = await exchange(nil)
                    let delay = cadence.delayAfterExchange(sentInput: false, bytesRead: bytesRead)
                    if delay > .zero {
                        do { try await Task.sleep(for: delay) } catch { return }
                    }
                } else {
                    await send(input)
                    // Input went out: poll again immediately so the echo and
                    // any follow-up keystroke batch at transport speed.
                    _ = cadence.delayAfterExchange(sentInput: true, bytesRead: 0)
                }
            } else {
                // Not live. Opening/reconnecting is transient busy-work and
                // stays responsive; a stopped/never-opened/exited/disconnected
                // terminal backs off instead of waking at the 50 Hz busy rate.
                let delay = cadence.delayWhileInactive(opening: opening, exchangeInFlight: exchangeInFlight)
                do { try await Task.sleep(for: delay) } catch { return }
            }
        }
    }

    func enqueue(_ data: Data) {
        guard alive else { return }
        guard pendingInput.count + data.count <= 64 * 1024 else {
            status = IDELanguageRunText.t("输入过多，请分段粘贴。", "Too much input; paste in smaller parts.")
            return
        }
        pendingInput.append(data)
    }

    func send(_ data: Data) async {
        // ETX bytes ride the input stream in order (the interrupt key is
        // line-discipline input, not an out-of-band signal), so no byte is
        // split out here.
        await exchange(String(decoding: data, as: UTF8.self))
    }

    func resize(columns: Int, rows: Int) async {
        self.columns = columns; self.rows = rows
        if let sessionID { await sessions.resize(sessionID: sessionID, columns: columns, rows: rows, runID: id) }
    }

    /// The interrupt key: a real terminal Ctrl-C writes ETX (0x03) to the
    /// pty; the line discipline then signals the FOREGROUND process group
    /// (ISIG is on for a foreground job), so the running command aborts and
    /// the interactive shell survives — exactly what a user expects. The
    /// byte rides the same ordered input queue as typed text. The explicit
    /// per-session signal API stays available for callers that mean
    /// "terminate this session" rather than the interrupt key.
    func interrupt() async {
        enqueue(Data([3]))
    }

    func close() async {
        token.cancel()
        openingGeneration = UUID()
        openingTask?.cancel()
        openingTask = nil
        opening = false
        waitingForLinuxUpgrade = false
        pendingInput.removeAll()
        let closingSession = sessionID
        alive = false
        sessionID = nil
        status = String(localized: "terminal.status.closed")
        if let closingSession { await sessions.close(sessionID: closingSession, runID: id) }
    }

    /// One visible-loop iteration (flush pending input / drain output), with
    /// the cadence sleep left to the caller. DEBUG-only seam so the cadence
    /// measurements drive the real production body instead of a copy.
    #if DEBUG
    func pollOnceForTesting() async {
        guard alive, !exchangeInFlight else { return }
        let input = pendingInput
        pendingInput.removeAll(keepingCapacity: true)
        if input.isEmpty { _ = await exchange(nil) }
        else { await send(input) }
    }
    #endif

    @discardableResult
    private func exchange(_ input: String?) async -> Int {
        guard let sessionID, alive, !exchangeInFlight else { return 0 }
        exchangeInFlight = true
        defer { exchangeInFlight = false }
        do {
            let result = try await sessions.exchange(sessionID: sessionID, input: input, waitMs: 50, maxBytes: 64 * 1024, runID: id, cancellation: token, forTerminal: true)
            guard self.sessionID == sessionID else { return 0 }
            append(result.terminalOutput ?? Data(result.output.utf8))
            alive = result.alive
            if !alive {
                if result.failure == LinuxGuestInteractiveSession.outputOverflowFailureCode {
                    // Known recoverable failure: localized presentation; the
                    // technical detail is logged at the failure site.
                    status = String(localized: "terminal.status.output_overflow")
                } else if let failure = result.failure {
                    status = failure
                } else {
                    status = result.exitCode.map { String(format: String(localized: "terminal.status.exited_code"), Int64($0)) } ?? String(localized: "terminal.status.exited")
                }
                // Keystrokes accepted while this final blocking read was in
                // flight belonged to the shell that just exited; never carry
                // them into the next session opened on this owner.
                pendingInput.removeAll()
                self.sessionID = nil
            } else if result.bytesRead == 0 {
                // Distinguishes a live shell that has not written anything
                // yet from output that was read but not returned.
                status = String(localized: "terminal.status.waiting_output")
            } else {
                status = String(localized: "terminal.status.running")
            }
            return result.bytesRead
        } catch is CancellationError {
            // Cooperative cancellation of the VIEW's poll loop (panel close,
            // fullscreen transition) or of the owner's own close token is not
            // a disconnect: the session stays owned and a later visible loop
            // resumes it. Genuine backend outcomes still take the branches
            // below and mark the shell dead.
            return 0
        } catch let error as LinuxGuestError {
            guard self.sessionID == sessionID else { return 0 }
            alive = false
            pendingInput.removeAll()
            if case .imageNotQualified = error {
                let failure = await residentImageFailure()
                guard self.sessionID == sessionID else { return 0 }
                missingImageID = failure.imageID
                status = failure.status
            } else {
                status = String(describing: error)
            }
        } catch {
            guard self.sessionID == sessionID else { return 0 }
            alive = false
            pendingInput.removeAll()
            status = String(describing: error)
        }
        return 0
    }

    private func append(_ data: Data) {
        outputEnd += data.count
        output.append(data)
        if output.count > 1024 * 1024 { output = Data(output.suffix(1024 * 1024)) }
        presentation.consume(output, byteEnd: outputEnd, generation: outputGeneration)
    }
}

struct LocalTerminalView: View {
    let owner: LocalTerminalOwner
    /// Embedded panels (the IDE bottom panel) must not create their own
    /// navigation chrome; the panel owns placement and the hide affordance.
    /// Session lifetime is unaffected by either presentation: the owner comes
    /// from the app-lifetime `LocalTerminalStore`, so closing the panel never
    /// stops the shell.
    var embedded: Bool = false
    /// On-demand screen for the SAME resolved environment this terminal runs
    /// in. nil for surfaces that do not offer a local Linux screen (the
    /// remote SSH path stays unchanged either way). The owner only opens the
    /// screen on demand — never at guest boot.
    var display: LocalLinuxDisplayOwner? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var installModel: LinuxImageInstallModel?
    @State private var expanded = false
    private enum Panel: Identifiable {
        case ports
        case display(LocalLinuxDisplayOwner)
        case acceleration(LocalLinuxDisplayOwner)
        var id: String {
            switch self { case .ports: "ports"; case .display: "display"; case .acceleration: "acceleration" }
        }
    }
    @State private var panel: Panel?

    var body: some View {
        if embedded {
            Group {
                if expanded { Color.clear }
                else { content }
            }
            .fullScreenCover(isPresented: $expanded) {
                LocalTerminalView(owner: owner, display: display)
            }
        } else {
            NavigationStack {
                content
                    .navigationTitle(String(localized: "terminal.title"))
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button(String(localized: "terminal.hide")) { dismiss() }.accessibilityIdentifier("terminal.fullscreen.close") }
                        ToolbarItemGroup(placement: .primaryAction) {
                            Button {
                                Task { await owner.resetAndStart() }
                            } label: { Label(String(localized: "terminal.restart"), systemImage: "arrow.clockwise") }
                                .disabled(owner.opening)
                            Button(role: .destructive) {
                                Task { await owner.close() }
                            } label: { Label(String(localized: "terminal.end_session"), systemImage: "stop.circle") }
                                .disabled(!owner.alive && !owner.opening)
                        }
                    }
            }
        }
    }

    private var content: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Circle()
                    .fill(owner.alive ? Color.green : (owner.opening ? Color.orange : Color.secondary))
                    .frame(width: 8, height: 8)
                Text(owner.status).font(.caption).lineLimit(1)
                Spacer(minLength: 8)
                if let display, display.screenEntryAvailable {
                    Button { panel = .display(display) } label: {
                        Image(systemName: "display")
                            .frame(width: 44, height: 44)
                    }
                    .buttonStyle(.borderless)
                    .disabled(display.state == .stopping)
                    .accessibilityLabel(IDELanguageRunText.t("屏幕", "Screen"))
                    .accessibilityIdentifier("terminal.display")
                    Button { panel = .acceleration(display) } label: {
                        Image(systemName: "cpu")
                            .frame(width: 44, height: 44)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(IDELanguageRunText.t("图形与加速", "Graphics and acceleration"))
                    .accessibilityIdentifier("terminal.acceleration")
                }
                Button("portforward.title", systemImage: "network") { panel = .ports }
                    .labelStyle(.iconOnly)
                    .frame(width: 44, height: 44)
                    .accessibilityIdentifier("terminal.ports")
                if embedded {
                    Button { expanded = true } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .frame(width: 44, height: 44)
                    }
                    .accessibilityLabel(IDELanguageRunText.t("全屏终端", "Full screen terminal"))
                    .accessibilityIdentifier("terminal.fullscreen")
                    Button {
                        Task { await owner.resetAndStart() }
                    } label: { Image(systemName: "arrow.clockwise").frame(width: 44, height: 44) }
                        .buttonStyle(.borderless)
                        .disabled(owner.opening)
                        .accessibilityLabel(String(localized: "terminal.restart"))
                    Button(role: .destructive) {
                        Task { await owner.close() }
                    } label: { Image(systemName: "stop.circle").frame(width: 44, height: 44) }
                        .buttonStyle(.borderless)
                        .disabled(!owner.alive && !owner.opening)
                        .accessibilityLabel(String(localized: "terminal.end_session"))
                        .accessibilityIdentifier("terminal.stop")
                }
            }
            .buttonStyle(.borderless)
            .padding(.leading, 12)
            .padding(.trailing, 4)
            .background(.bar)
            Divider()
            TerminalControls(presentation: owner.presentation, interactive: owner.alive, send: owner.enqueue)
            Divider()
            SSHEmulatorView(output: owner.output, byteEnd: owner.outputEnd, generation: owner.outputGeneration,
                presentation: owner.presentation, isInteractive: owner.alive,
                onSend: { data in owner.enqueue(data) },
                onResize: { columns, rows in Task { await owner.resize(columns: columns, rows: rows) } })
            if owner.waitingForLinuxUpgrade {
                LinuxRuntimeUpgradeProgress()
                    .padding()
            } else if let missingID = owner.missingImageID,
               let model = installModel, model.imageID == missingID {
                LinuxImageInstallCard(
                    model: model,
                    onInstalled: { await owner.open() }
                )
                .padding()
                .task { await model.refresh() }
            } else if owner.missingImageID == nil, !owner.alive {
                Button(owner.opening ? String(localized: "terminal.starting") : String(localized: "terminal.start")) { Task { await owner.open() } }
                    .buttonStyle(.borderedProminent)
                    .disabled(owner.opening)
                    .padding()
            }
        }
        .sheet(item: $panel) { destination in
            switch destination {
            case .ports: NavigationStack { LinuxPortManagementView() }
            case .display(let display):
                LocalLinuxDisplayView(owner: display)
                    .accessibilityIdentifier("terminal.display.sheet")
            case .acceleration(let display):
                LocalLinuxAccelerationView(owner: owner.acceleration, display: display)
            }
        }
        .task(id: display?.environmentID) {
            // Resolves the exact environment so the Screen entry appears only
            // for a real local Linux environment; a view cancellation only
            // stops the resolution, never a running display.
            await display?.prepare()
        }
        .task(id: owner.missingImageID) {
            if let missingID = owner.missingImageID, installModel?.imageID != missingID {
                installModel = LinuxImageInstallModel(imageID: missingID)
            }
        }
        .task {
            // Opening a shell here is the explicit intent of presenting this
            // panel; a live session is reused, never restarted. Cancelling
            // this task on panel close only stops polling.
            await owner.startIfNeeded()
            await owner.pollWhileVisible()
        }
    }
}
