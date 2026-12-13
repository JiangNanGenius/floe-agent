#if canImport(SwiftUI) && canImport(UIKit)
import Foundation
import SwiftUI
import UIKit
import FloeExecution
import FloeTools

/// Associates the existing shared download with the run that is waiting for
/// it. Entries represent service calls, never a view-owned download or timer.
///
/// Each entry owns one waiter lease: its own derived token can cancel only
/// that wait. The shared job stops when its last waiter leaves; the settings
/// card's explicit cancel is the separate global path.
@MainActor
final class TaskRuntimePreparationCenter: ObservableObject {
    static let shared = TaskRuntimePreparationCenter()

    struct Activity: Identifiable, Sendable {
        let id: UUID
        let runID: UUID
        let jobID: String
        let environmentID: String?
        /// Monotonic per-center generation. A banner for a run always shows
        /// the newest activity and an `end` removes only its exact activity,
        /// so a late callback can never hide a newer one.
        let generation: UInt64
        /// This waiter's own cancellation signal. Cancelling it stops only
        /// this wait; the shared image job stops only if this was its last
        /// waiter. It is never the caller's shared token.
        let waitToken: CancellationToken
        /// The live shared attempt this activity joined, bound by
        /// `EnvironmentPackageJobs` once the attempt exists. The banner shows
        /// job phases/bytes only for this exact attempt, never for a newer one.
        var attemptEpoch: UUID?

        var isUpgrade: Bool { jobID == FloePlatformServices.residentRecoveryJobID }
    }

    @Published private(set) var activities: [Activity] = []
    /// Activities whose wait token was cancelled and whose lease is unwinding.
    /// The banner shows an honest "cancelling" label instead of leaving an
    /// unexplained spinner; `end` removes the entry.
    @Published private(set) var cancelling: Set<UUID> = []
    private var nextGeneration: UInt64 = 0

    /// Registers one run-owned wait. Returns nil when there is no run to tie
    /// the activity to (settings/card callers have no task banner) or when the
    /// wait token was already cancelled before the activity could appear.
    func begin(
        runID: UUID?,
        imageID: String,
        environmentID: String?,
        waitToken: CancellationToken,
        jobID: String? = nil
    ) -> Activity? {
        guard let runID, !waitToken.isCancelled else { return nil }
        nextGeneration &+= 1
        let activity = Activity(
            id: UUID(),
            runID: runID,
            jobID: jobID ?? (LinuxImageInstallModel.jobPrefix + imageID),
            environmentID: environmentID,
            generation: nextGeneration,
            waitToken: waitToken,
            attemptEpoch: nil
        )
        activities = activities + [activity]
        return activity
    }

    /// Removes exactly one activity generation. An older callback cannot clear
    /// a newer activity for the same run.
    func end(_ id: UUID?) {
        guard let id else { return }
        activities = activities.filter { $0.id != id }
        if cancelling.contains(id) {
            cancelling = cancelling.subtracting([id])
        }
    }

    /// Binds this activity to the shared attempt every waiter actually joined.
    func bind(_ id: UUID?, attemptEpoch: UUID?) {
        guard let id, let attemptEpoch,
              let index = activities.firstIndex(where: { $0.id == id }) else { return }
        var updated = activities
        updated[index].attemptEpoch = attemptEpoch
        activities = updated
    }

    /// Cancels every wait owned by this task. Only this task's leases are
    /// released; another task waiting on the same image keeps its download.
    func cancelAll(runID: UUID) {
        var next = cancelling
        for activity in activities where activity.runID == runID {
            next.insert(activity.id)
            activity.waitToken.cancel()
        }
        cancelling = next
    }

    func isCancelling(_ id: UUID) -> Bool {
        cancelling.contains(id)
    }
}

struct TaskRuntimePreparationBanner: View {
    let runID: UUID?
    @Environment(ThreadLinuxStartup.self) private var startup: ThreadLinuxStartup?
    @ObservedObject private var center = TaskRuntimePreparationCenter.shared
    @ObservedObject private var jobs = EnvironmentPackageJobs.shared
    @State private var details: TaskRuntimePreparationCenter.Activity?

    var body: some View {
        if let activity = currentActivity {
            let jobID = activity.jobID
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    if !activity.isUpgrade { ProgressView().controlSize(.small) }
                    Text(center.isCancelling(activity.id)
                         ? String(localized: "envmgr.cancelling")
                         : activity.isUpgrade ? String(localized: "app.bilingual.a61ab7aa465dca3d")
                         : phaseText(for: activity, jobID: jobID))
                        .font(.subheadline)
                    Spacer()
                    Button("action.details") { details = activity }
                        .font(.subheadline)
                    if !center.isCancelling(activity.id) {
                        Button("action.cancel") {
                            // Task-scoped: releases only this run's waits. The
                            // shared job stops only if this was the last user.
                            center.cancelAll(runID: activity.runID)
                        }
                        .font(.subheadline)
                    }
                }
                if activity.isUpgrade {
                    if isLiveAttempt(activity, jobID: jobID) && !center.isCancelling(activity.id) {
                        LinuxRuntimeUpgradeProgress()
                    } else {
                        ProgressView(value: nil as Double?).progressViewStyle(.linear)
                    }
                } else if let transfer = liveTransfer(for: activity, jobID: jobID) {
                    if let total = transfer.totalBytes, total > 0 {
                        ProgressView(value: min(Double(transfer.receivedBytes) / Double(total), 1))
                        Text("\(Int(min(Double(transfer.receivedBytes) / Double(total), 1) * 100))% · \(size(transfer.receivedBytes)) / \(size(total))\(rate(transfer.bytesPerSecond))")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text("\(size(transfer.receivedBytes))\(rate(transfer.bytesPerSecond))")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.horizontal).padding(.vertical, 8)
            .background(.regularMaterial)
            .accessibilityIdentifier("thread.runtime.preparation")
            .sheet(item: $details) { activity in
                RuntimePreparationDetails(activity: activity)
            }
        } else if let runID, let startup, let status = startup.bannerStatus(runID: runID) {
            LinuxStartupProgressRow(status: status)
                .padding(.horizontal)
                .padding(.vertical, 8)
                .background(.regularMaterial)
        }
    }

    /// The newest activity for this exact run. Activity identity includes the
    /// run id and environment hint; another task's status can never be shown.
    private var currentActivity: TaskRuntimePreparationCenter.Activity? {
        guard let runID else { return nil }
        return center.activities
            .filter { $0.runID == runID }
            .max { $0.generation < $1.generation }
    }

    /// True only while the activity is bound to the attempt the store still
    /// owns. A completed attempt's status is never rendered as a newer one's.
    private func isLiveAttempt(
        _ activity: TaskRuntimePreparationCenter.Activity,
        jobID: String
    ) -> Bool {
        guard let epoch = activity.attemptEpoch else { return false }
        return jobs.attemptEpoch(id: jobID) == epoch
    }

    private func phaseText(
        for activity: TaskRuntimePreparationCenter.Activity,
        jobID: String
    ) -> String {
        guard isLiveAttempt(activity, jobID: jobID),
              let phase = jobs.phases[jobID] else {
            return String(localized: "runtime.preparation.waiting")
        }
        return LinuxImageInstallCard.phaseText(phase)
    }

    private func liveTransfer(
        for activity: TaskRuntimePreparationCenter.Activity,
        jobID: String
    ) -> LinuxImageTransferSnapshot? {
        guard isLiveAttempt(activity, jobID: jobID) else { return nil }
        return jobs.transfers[jobID]
    }

    private func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private func rate(_ bytes: Int64) -> String {
        bytes > 0 ? " · \(size(bytes))/s" : ""
    }
}

/// A single reader for the live thread. Only the matching tool card and the
/// fallback banner observe the clock; the transcript itself never polls.
@MainActor @Observable
final class ThreadLinuxStartup {
    private(set) var snapshot: LinuxStartupSnapshot?
    private var visibleRows: Set<UUID> = []

    func observe(runID: UUID?, service: LinuxGuestCommandService?) async {
        guard !Task.isCancelled else { return }
        snapshot = nil
        guard let runID, let service else { return }
        while !Task.isCancelled {
            let next = await service.sharedStartupSnapshot(waitingRunID: runID)
            guard !Task.isCancelled else { return }
            if next != snapshot { snapshot = next }
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
        }
    }

    func setVisible(_ visible: Bool, row: UUID) {
        if visible { visibleRows.insert(row) } else { visibleRows.remove(row) }
    }

    func bannerStatus(runID: UUID) -> LinuxSharedStartupStatus? {
        guard visibleRows.isEmpty, snapshot?.runID == runID else { return nil }
        return snapshot?.status
    }
}

struct LinuxToolStartupRow: View {
    let runID: UUID
    let callID: String
    let toolName: String
    @Environment(ThreadLinuxStartup.self) private var startup: ThreadLinuxStartup?
    @State private var rowID = UUID()

    var body: some View {
        if let startup, let snapshot = startup.snapshot,
           snapshot.isWaiting(runID: runID, callID: callID, toolName: toolName) {
            LinuxStartupProgressRow(status: snapshot.status)
                .onScrollVisibilityChange(threshold: 0.5) { visible in
                    startup.setVisible(visible, row: rowID)
                }
                .onDisappear { startup.setVisible(false, row: rowID) }
        }
    }
}

struct LinuxStartupProgressRow: View {
    let status: LinuxSharedStartupStatus

    var floating = false

    private var step: Int {
        switch status.progress {
        case nil, .preparing, .engine, .firmware: 0
        case .kernel: 1
        case .drivers: 2
        case .disk: 3
        case .supervisor: 4
        }
    }

    private var phase: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small).accessibilityHidden(true)
            Text((floating ? "Linux · " : "") + (status.progress ?? .preparing).label)
                .font(.subheadline.weight(.medium))
        }
    }

    @ViewBuilder private var timer: some View {
        if let elapsed = status.elapsedSeconds {
            Text(Duration.seconds(elapsed).formatted(.units(allowed: [.minutes, .seconds])))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    phase.fixedSize(horizontal: true, vertical: false)
                    Spacer(minLength: 4)
                    timer.fixedSize()
                }
                VStack(alignment: .leading, spacing: 4) {
                    phase.fixedSize(horizontal: false, vertical: true)
                    timer
                }
            }
            HStack(spacing: 4) {
                ForEach(0..<5) { index in
                    Capsule()
                        .fill(index <= step ? Color.accentColor.opacity(index == step ? 0.6 : 1) : Color.secondary.opacity(0.2))
                        .frame(height: 3)
                }
            }
            .accessibilityHidden(true)
            if status.waitingForSlowBoot {
                Text("execution.shared.boot_waiting").font(.caption).foregroundStyle(.secondary)
            } else if status.compatibilityMode {
                Text("execution.shared.boot_compatibility").font(.caption).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
        .background { if !floating { LinuxStartupRowMarker() } }
        .accessibilityIdentifier("execution.shared.startup_progress")
    }
}

/// Existing inline indicators take precedence when visible. A marker belongs
/// to its UIKit window, so another scene or a covered sheet cannot hide progress.
private struct LinuxStartupRowMarker: UIViewRepresentable {
    @MainActor static let rows = NSHashTable<UIView>.weakObjects()
    func makeUIView(context: Context) -> UIView {
        let marker = UIView()
        marker.isUserInteractionEnabled = false
        Self.rows.add(marker)
        return marker
    }
    func updateUIView(_ uiView: UIView, context: Context) {}

    static func visible(in window: UIWindow) -> Bool {
        var front = window.rootViewController
        while let presented = front?.presentedViewController { front = presented }
        return rows.allObjects.contains { row in
            guard row.window === window, let top = front?.viewIfLoaded, row.isDescendant(of: top),
                  row.bounds.height > 0 else { return false }
            var rect = row.convert(row.bounds, to: window)
            var parent = row.superview
            while let view = parent {
                if view.isHidden || view.alpha < 0.01 { return false }
                if view.clipsToBounds { rect = rect.intersection(view.convert(view.bounds, to: window)) }
                parent = view.superview
            }
            return !rect.isNull && rect.height >= row.bounds.height / 2
        }
    }
}

/// Covers starts without an owning chat card (prestart, IDE, package jobs,
/// editors and detached jobs). No timer runs while the physical machine is idle.
/// Attach to the existing scene window so a sheet cannot cover the indicator.
/// Never create a key window, intercept touches, or initiate a start.
struct LinuxStartupSceneMonitor: UIViewRepresentable {
    func makeUIView(context: Context) -> Anchor { Anchor() }
    func updateUIView(_ uiView: Anchor, context: Context) {}
    static func dismantleUIView(_ uiView: Anchor, coordinator: ()) { uiView.stop() }

    final class Anchor: UIView {
        private weak var sceneWindow: UIWindow?
        private var reader: Task<Void, Never>?
        private var indicator: UIHostingController<Indicator>?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard let window, window !== sceneWindow else { return }
            stop()
            sceneWindow = window
            let center = NotificationCenter.default
            for name in [LinuxSharedStartupStatus.activityChanged, UIScene.didActivateNotification,
                         UIScene.didEnterBackgroundNotification] {
                center.addObserver(self, selector: #selector(refresh), name: name, object: nil)
            }
            readStartup()
        }

        @objc nonisolated private func refresh() {
            Task { @MainActor [weak self] in self?.readStartup() }
        }

        private func readStartup() {
            reader?.cancel()
            reader = Task { [weak self] in
                while !Task.isCancelled {
                    let status = await FloePlatformServices.shared.activeLinuxStartup()
                    guard !Task.isCancelled, let self else { return }
                    guard let status, let window = self.sceneWindow,
                          window.windowScene?.activationState == .foregroundActive else {
                        self.hide()
                        return
                    }
                    self.present(status, in: window)
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                }
            }
        }

        func present(_ status: LinuxSharedStartupStatus, in window: UIWindow) {
            guard status.attempt != nil, !LinuxStartupRowMarker.visible(in: window) else {
                hide()
                return
            }
            let content = Indicator(status: status)
            if let indicator {
                indicator.rootView = content
                window.bringSubviewToFront(indicator.view)
                return
            }
            let host = UIHostingController(rootView: content)
            host.sizingOptions = .intrinsicContentSize
            host.safeAreaRegions = []
            let view = host.view!
            view.backgroundColor = .clear
            view.isUserInteractionEnabled = false
            view.translatesAutoresizingMaskIntoConstraints = false
            window.addSubview(view)
            let guide = window.safeAreaLayoutGuide
            let width = view.widthAnchor.constraint(equalToConstant: 360)
            width.priority = .defaultHigh
            NSLayoutConstraint.activate([
                width, view.widthAnchor.constraint(lessThanOrEqualTo: guide.widthAnchor, constant: -24),
                view.centerXAnchor.constraint(equalTo: guide.centerXAnchor),
                view.topAnchor.constraint(equalTo: guide.topAnchor, constant: 52)
            ])
            indicator = host
        }

        private func hide() {
            indicator?.view.removeFromSuperview()
            indicator = nil
        }

        func stop() {
            NotificationCenter.default.removeObserver(self)
            reader?.cancel()
            reader = nil
            hide()
            sceneWindow = nil
        }
    }

    private struct Indicator: View {
        let status: LinuxSharedStartupStatus
        var body: some View {
            LinuxStartupProgressRow(status: status, floating: true)
                .padding(.horizontal, 14).padding(.vertical, 9)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
                .shadow(color: .black.opacity(0.12), radius: 6, y: 2)
        }
    }
}

/// Opened only when the user taps Details. It mirrors the same bound attempt's
/// phase and REAL byte counters; it never starts a second job and offers no
/// second cancel path (the compact banner owns the task-scoped cancel).
private struct RuntimePreparationDetails: View {
    let activity: TaskRuntimePreparationCenter.Activity
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var center = TaskRuntimePreparationCenter.shared
    @ObservedObject private var jobs = EnvironmentPackageJobs.shared

    private var jobID: String { activity.jobID }

    /// The sheet holds a value snapshot taken at presentation time; the live
    /// center entry is the authority for the attempt binding. Without this a
    /// sheet opened in the pre-attempt "waiting" window would never observe
    /// the epoch written after the shared attempt starts.
    private var isLiveAttempt: Bool {
        guard let epoch = center.activities.first(where: { $0.id == activity.id })?.attemptEpoch else {
            return false
        }
        return jobs.attemptEpoch(id: jobID) == epoch
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Label(String(localized: "settings.exec.linux.section"), systemImage: "shippingbox")
                        .font(.headline)
                    Text(phaseText)
                        .font(.subheadline)
                    if let transfer = liveTransfer {
                        if let total = transfer.totalBytes, total > 0 {
                            ProgressView(value: min(Double(transfer.receivedBytes) / Double(total), 1))
                            Text("\(Int(min(Double(transfer.receivedBytes) / Double(total), 1) * 100))% · \(size(transfer.receivedBytes)) / \(size(total))\(rate(transfer.bytesPerSecond))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            Text("\(size(transfer.receivedBytes))\(rate(transfer.bytesPerSecond))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    if jobs.failures.contains(jobID), let message = jobs.messages[jobID], !message.isEmpty {
                        Text(message)
                            .font(.caption)
                            .foregroundStyle(FloeTheme.destructive)
                            .textSelection(.enabled)
                    }
                }
                .padding()
            }
            .navigationTitle("runtime.preparation.title")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("action.done") { dismiss() }
                }
            }
        }
    }

    private var phaseText: String {
        guard isLiveAttempt, let phase = jobs.phases[jobID] else {
            return String(localized: "runtime.preparation.waiting")
        }
        return LinuxImageInstallCard.phaseText(phase)
    }

    private var liveTransfer: LinuxImageTransferSnapshot? {
        guard isLiveAttempt else { return nil }
        return jobs.transfers[jobID]
    }

    private func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private func rate(_ bytes: Int64) -> String {
        bytes > 0 ? " · \(size(bytes))/s" : ""
    }
}
#endif
