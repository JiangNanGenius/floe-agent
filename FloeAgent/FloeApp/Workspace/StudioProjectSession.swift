// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import FloeCore
import FloeTools
import FloeWorkspace
import SwiftUI
import Combine

/// Thread-safe commit fence for Studio session writes. `WorkspaceFileService`
/// checks `assertWritable` synchronously right before an atomic commit, so a
/// session retired while awaiting a snapshot can never write into a path that
/// has been closed, moved or replaced by another project.
final class StudioWriteGate: @unchecked Sendable {
    struct Ticket: Sendable, Equatable {
        let id: UUID
        let resolvedPath: String
        let sessionID: UUID
    }
    private struct Entry {
        let ticket: Ticket
        var invalidated: Bool
    }
    private let lock = NSLock()
    private var active: [String: Entry] = [:]

    func begin(root: URL, relativePath: String, sessionID: UUID) throws -> Ticket {
        let resolved = root.appendingPathComponent(relativePath).standardizedFileURL.resolvingSymlinksInPath().path
        return try lock.withLock {
            if let existing = active[resolved], existing.ticket.sessionID != sessionID {
                throw PersonalFileActionError.busy
            }
            let ticket = Ticket(id: UUID(), resolvedPath: resolved, sessionID: sessionID)
            active[resolved] = Entry(ticket: ticket, invalidated: false)
            return ticket
        }
    }

    func end(_ ticket: Ticket) {
        lock.withLock {
            if active[ticket.resolvedPath]?.ticket.id == ticket.id {
                active[ticket.resolvedPath] = nil
            }
        }
    }

    func invalidate(sessionID: UUID) {
        lock.withLock {
            for key in active.keys where active[key]?.ticket.sessionID == sessionID {
                active[key]?.invalidated = true
            }
        }
    }

    func invalidateAll() {
        lock.withLock {
            for key in active.keys { active[key]?.invalidated = true }
        }
    }

    func assertWritable(_ url: URL) throws {
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        if lock.withLock({ active[path]?.invalidated == true }) { throw CancellationError() }
    }
}

/// Classifies save failures so connectivity loss stays retryable while
/// permission, capacity and other persistent failures surface actionable
/// bilingual guidance instead of an endless "Pending sync" or raw error codes.
@MainActor enum StudioSaveDiagnostics {
    static func isConflict(_ error: Error) -> Bool {
        if let sync = error as? StudioSyncError, case .conflict = sync { return true }
        if let tool = error as? WorkspaceToolError, case .conflict = tool { return true }
        if let content = error as? PersonalContentError, case .changedDocument = content { return true }
        if case FloeError.validationFailed(let message) = error, message.contains("file_changed") { return true }
        return false
    }

    static func isTransientRemote(_ error: Error) -> Bool {
        if isConflict(error) { return false }
        if let sync = error as? StudioSyncError {
            if case .offline = sync { return true }
            return false
        }
        if let network = error as? NetworkWorkspaceError {
            switch network.code {
            case .networkUnreachable, .timedOut: return true
            case .remoteRejected:
                let status = httpStatus(network)
                return status != 507 && status != 413 && network.retryable
            default: return false
            }
        }
        if let urlError = error as? URLError {
            return urlError.code != .cancelled
        }
        if let cocoa = cocoaCode(error) {
            switch cocoa {
            case .fileWriteOutOfSpace, .fileWriteNoPermission, .fileReadNoPermission, .fileReadTooLarge,
                 .fileWriteFileExists, .fileWriteInvalidFileName, .fileWriteInapplicableStringEncoding,
                 .fileNoSuchFile, .fileReadNoSuchFile:
                return false
            default: break
            }
        }
        if let posix = posixCode(error) {
            switch posix {
            case ENOSPC, EDQUOT, EACCES, EPERM, EROFS, EFBIG, ENOENT, ENOTDIR, EISDIR, ENAMETOOLONG:
                return false
            default: break
            }
        }
        if let tool = error as? WorkspaceToolError {
            switch tool {
            case .conflict, .tooLarge, .notFound, .invalidArguments, .escapesRoot, .secretFile,
                 .isDirectory, .alreadyExists, .alreadyExistsOverwritable, .unsupportedContent, .unsupportedScope:
                return false
            default: return true
            }
        }
        if let content = error as? PersonalContentError {
            switch content {
            case .invalidProject, .storageUnavailable, .invalidName, .outsideLibrary, .deleted, .restoreParentFirst:
                return false
            default: return true
            }
        }
        if case FloeError.validationFailed(let message) = error {
            if message.contains("file too large") || message.contains("expected_sha256")
                || message.contains("replace requires") { return false }
        }
        // SSH tunnels, host sleep and helper restarts surface as transport
        // errors; keep the save pending so reconnect/foreground retries it.
        return true
    }

    static func classify(_ error: Error, isRemote: Bool) -> (state: StudioProjectSession.State, detail: String) {
        if isConflict(error) {
            return (.conflict, StudioSyncError.conflict.localizedDescription)
        }
        if isRemote && isTransientRemote(error) {
            return (.waiting, StudioSyncError.offline.localizedDescription)
        }
        if let network = error as? NetworkWorkspaceError {
            switch network.code {
            case .authenticationFailed, .credentialMissing:
                return (.failed, IDELanguageRunText.t(
                    "没有写入权限或登录凭据已失效。修改已保留在空间；请检查服务器权限或重新连接后重试，或另存副本。",
                    "Write permission is missing or credentials have expired. Your edits are kept in Space; check server permissions or reconnect and retry, or save a copy."))
            case .readOnly:
                return (.failed, IDELanguageRunText.t(
                    "该网络位置为只读，无法写回。修改已保留在空间，可另存副本。",
                    "This network location is read-only. Your edits are kept in Space; save a copy instead."))
            case .notFound:
                return (.failed, missingOriginalDetail)
            default:
                if httpStatus(network) == 507 {
                    return (.failed, capacityDetail)
                }
                if httpStatus(network) == 401 || httpStatus(network) == 403 {
                    return (.failed, IDELanguageRunText.t(
                        "服务器拒绝了写入权限。修改已保留在空间；请检查服务器权限后重试，或另存副本。",
                        "The server denied write permission. Your edits are kept in Space; check server permissions and retry, or save a copy."))
                }
                if httpStatus(network) == 413 {
                    return (.failed, tooLargeDetail)
                }
                if httpStatus(network) == 423 {
                    return (.failed, IDELanguageRunText.t(
                        "原文件已被锁定，无法写回。修改已保留在空间，可稍后重试或另存副本。",
                        "The original file is locked. Your edits are kept in Space; retry later or save a copy."))
                }
                return (.failed, fallbackDetail(network.safeDetail))
            }
        }
        if let sync = error as? StudioSyncError, case .copyRequired = sync {
            return (.failed, sync.localizedDescription)
        }
        if let cocoa = cocoaCode(error) {
            switch cocoa {
            case .fileWriteOutOfSpace: return (.failed, capacityDetail)
            case .fileWriteNoPermission, .fileReadNoPermission:
                return (.failed, IDELanguageRunText.t(
                    "没有写入权限。修改已保留在空间；请检查文件夹权限后重试，或另存副本。",
                    "Write permission is missing. Your edits are kept in Space; check folder permissions and retry, or save a copy."))
            case .fileReadTooLarge: return (.failed, tooLargeDetail)
            case .fileNoSuchFile, .fileReadNoSuchFile: return (.failed, missingOriginalDetail)
            default: break
            }
        }
        if let posix = posixCode(error) {
            switch posix {
            case ENOSPC, EDQUOT: return (.failed, capacityDetail)
            case EACCES, EPERM, EROFS:
                return (.failed, IDELanguageRunText.t(
                    "没有写入权限。修改已保留在空间；请检查文件夹权限后重试，或另存副本。",
                    "Write permission is missing. Your edits are kept in Space; check folder permissions and retry, or save a copy."))
            case EFBIG: return (.failed, tooLargeDetail)
            case ENOENT, ENOTDIR: return (.failed, missingOriginalDetail)
            default: break
            }
        }
        if let tool = error as? WorkspaceToolError {
            switch tool {
            case .tooLarge: return (.failed, tooLargeDetail)
            case .notFound: return (.failed, missingOriginalDetail)
            default: break
            }
        }
        if case FloeError.validationFailed(let message) = error, message.contains("file too large") {
            return (.failed, tooLargeDetail)
        }
        if let content = error as? PersonalContentError, case .storageUnavailable = content {
            return (.failed, capacityDetail)
        }
        let reason = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        return (.failed, fallbackDetail(reason))
    }

    private static var capacityDetail: String {
        IDELanguageRunText.t(
            "存储空间不足，无法写入工程。修改已保留在空间；请清理空间后重试，或另存副本。",
            "Not enough storage to write the project. Your edits are kept in Space; free up space and retry, or save a copy.")
    }
    private static var tooLargeDetail: String {
        IDELanguageRunText.t(
            "工程超过此位置的文件大小限制。修改已保留在空间，可导出或另存副本。",
            "The project exceeds this location’s file size limit. Your edits are kept in Space; export or save a copy.")
    }
    private static var missingOriginalDetail: String {
        IDELanguageRunText.t(
            "找不到原工程文件，可能已被移动或删除。修改已保留在空间，可另存副本。",
            "The original project file couldn’t be found or was moved. Your edits are kept in Space; save a copy.")
    }
    private static func fallbackDetail(_ reason: String) -> String {
        let clean = reason.split(separator: "\n").first.map(String.init) ?? reason
        let bounded = String(clean.prefix(160))
        return IDELanguageRunText.t(
            "无法保存到原工程（\(bounded)）。修改已保留在空间，请重试或另存副本。",
            "Couldn’t save to the original project (\(bounded)). Your edits are kept in Space; retry or save a copy.")
    }
    private static func cocoaCode(_ error: Error) -> CocoaError.Code? {
        if let cocoa = error as? CocoaError { return cocoa.code }
        let ns = error as NSError
        guard ns.domain == NSCocoaErrorDomain else { return nil }
        return CocoaError.Code(rawValue: ns.code)
    }
    private static func posixCode(_ error: Error) -> Int32? {
        let ns = error as NSError
        guard ns.domain == NSPOSIXErrorDomain else { return nil }
        return Int32(ns.code)
    }
    private static func httpStatus(_ error: NetworkWorkspaceError) -> Int? {
        guard let range = error.safeDetail.range(of: #"HTTP (\d{3})"#, options: .regularExpression) else { return nil }
        return Int(error.safeDetail[range].dropFirst(5).prefix(3))
    }
}

/// The Space original is the durable editing journal. Each checked write
/// advances both the file revision and the owner binding, even after dismissal.
@MainActor final class StudioProjectSession: ObservableObject {
    enum State: Equatable {
        case saved, saving, waiting, conflict, failed
        var title: String {
            switch self {
            case .saved: IDELanguageRunText.t("已保存", "Saved")
            case .saving: IDELanguageRunText.t("正在保存", "Saving")
            case .waiting: IDELanguageRunText.t("等待同步", "Pending sync")
            case .conflict: IDELanguageRunText.t("存在冲突", "Conflict")
            case .failed: IDELanguageRunText.t("保存失败", "Save failed")
            }
        }
        var icon: String {
            switch self {
            case .saved: "checkmark.circle"
            case .saving: "arrow.triangle.2.circlepath"
            case .waiting: "clock"
            case .conflict, .failed: "exclamationmark.triangle"
            }
        }
    }

    private static let workCommitted = Notification.Name("FloeStudioWorkCommitted")
    private final class WeakSession {
        weak var value: StudioProjectSession?
        init(_ value: StudioProjectSession) { self.value = value }
    }
    private static var liveIndex: [UUID: [WeakSession]] = [:]

    /// Active session that still owns a workspace center for `id`. Used by
    /// background delivery to reuse an isolated IDE session instead of
    /// opening a second writer for the same work.
    static func live(id: UUID) -> StudioProjectSession? {
        var entries = liveIndex[id] ?? []
        entries.removeAll { $0.value == nil || $0.value?.center == nil || $0.value?.retired == true }
        liveIndex[id] = entries.isEmpty ? nil : entries
        let active = entries.compactMap(\.value)
        return active.first(where: { $0.presenting }) ?? active.last
    }

    private static func index(_ session: StudioProjectSession, id: UUID) {
        var entries = liveIndex[id] ?? []
        entries.removeAll { $0.value == nil || $0.value === session }
        entries.append(WeakSession(session))
        liveIndex[id] = entries
    }

    private static func unindex(_ session: StudioProjectSession, id: UUID) {
        guard var entries = liveIndex[id] else { return }
        entries.removeAll { $0.value == nil || $0.value === session }
        liveIndex[id] = entries.isEmpty ? nil : entries
    }

    let sessionID = UUID()
    @Published private(set) var state: State = .saved
    @Published private(set) var detail: String?
    /// Non-blocking recovery-point warning after the original itself saved.
    @Published private(set) var historyNotice: String?
    @Published private(set) var savingCopy = false
    let project: WorkspaceProfessionalProject
    weak var center: WorkspaceCenter?
    private var debounce: Task<Void, Never>?
    private var writer: Task<Void, Never>?
    private var queued = false
    private var listeners = Set<AnyCancellable>()
    private var observed: String?
    private var checking = false
    private var retired = false
    private var dirtySinceSave = false
    private var gateRetries = 0
    private(set) var presenting = false
    var busy: Bool { writer != nil || project.saving }
    var hasUnsavedWork: Bool { dirtySinceSave || debounce != nil || queued || busy || state == .waiting }

    init(_ project: WorkspaceProfessionalProject, center: WorkspaceCenter) {
        self.project = project
        self.center = center
        Self.index(self, id: project.record.id)
        for name in [Notification.Name.floeStudioDocumentDidChange, Self.workCommitted] {
            // Library commits also arrive from a background actor. Combine
            // invokes each operator on the posting executor until a hop.
            NotificationCenter.default.publisher(for: name)
                .sink { @Sendable [weak self, id = project.record.id] notification in
                    guard notification.object as? UUID == id else { return }
                    Task { @MainActor in self?.schedule() }
                }
                .store(in: &listeners)
        }
        if project.isRemote {
            for name in [Notification.Name.floeNetworkDidReconnect, UIApplication.didBecomeActiveNotification] {
                NotificationCenter.default.publisher(for: name)
                    .sink { @Sendable [weak self] _ in Task { @MainActor in
                        guard let self, !self.retired, self.state == .waiting, self.debounce == nil, !self.busy else { return }
                        await self.flush()
                    } }.store(in: &listeners)
            }
        }
        NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)
            .sink { @Sendable [weak self] _ in Task { @MainActor in
                guard let self, !self.retired, self.presenting || self.state == .waiting else { return }
                await self.flush()
            } }.store(in: &listeners)
    }

    func reportConflict() {
        guard !retired else { return }
        debounce?.cancel()
        debounce = nil
        queued = false
        state = .conflict
        detail = StudioSyncError.conflict.localizedDescription
    }
    func reportRecoveryError(_ message: String) {
        guard !retired else { return }
        debounce?.cancel()
        debounce = nil
        queued = false
        state = .failed
        detail = IDELanguageRunText.t(
            "无法核验空间工作副本的已保存修订（\(message)）。原件未被覆盖，可重新载入原件或另存副本。",
            "Couldn't verify the Space working copy's saved revision (\(message)). The original was not overwritten; reload the original or save a copy.")
    }
    func begin() {
        guard !retired else { return }
        presenting = true
    }
    func end() async {
        presenting = false
        await flush()
    }

    /// Retires the session without losing Space edits: cancels pending timers
    /// and in-flight writers, fences late commits, and hands unsaved local
    /// work to the background delivery owner keyed by record ID.
    func retire() {
        guard !retired else { return }
        let handoffID = state != .conflict && hasUnsavedWork && !project.isRemote ? project.record.id : nil
        retired = true
        debounce?.cancel()
        debounce = nil
        queued = false
        writer?.cancel()
        presenting = false
        listeners.removeAll()
        center?.studioWriteGate.invalidate(sessionID: sessionID)
        center = nil
        Self.unindex(self, id: project.record.id)
        if let handoffID {
            NotificationCenter.default.post(name: Self.workCommitted, object: handoffID)
        }
    }

    /// Some native sessions commit without posting a library notification.
    /// Inspect their saved revision only while presented and never overlap probes.
    func probe() async {
        guard !retired, !checking, !busy, state == .saved, let center,
              (try? project.request.scope.validate(center)) != nil else { return }
        checking = true
        defer { checking = false }
        do {
            let current = try await project.revision()
            guard !Task.isCancelled, !retired, !busy,
                  current != project.binding.revision, current != observed else { return }
            observed = current
            schedule()
        } catch {
            guard !Task.isCancelled, !retired, !busy, state == .saved else { return }
            reportRecoveryError(StudioHistoryCaptureStatus.describe(error))
        }
    }

    func schedule() {
        guard !retired, state != .conflict, center != nil else { return }
        dirtySinceSave = true
        if busy { queued = true; return }
        state = .waiting
        debounce?.cancel()
        debounce = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            guard let self, !self.retired else { return }
            self.debounce = nil
            await self.flush()
        }
    }

    func flush() async {
        debounce?.cancel()
        debounce = nil
        guard !retired, state != .conflict, let center else { return }
        if let writer {
            queued = true
            await writer.value
            return
        }
        let task = Task { @MainActor in
            defer { self.writer = nil }
            var retriedNewRevision = false
            repeat {
                self.queued = false
                self.state = .saving
                let path = self.project.request.relativePath
                let ticket: StudioWriteGate.Ticket
                do {
                    ticket = try center.studioWriteGate.begin(
                        root: self.project.request.scope.root, relativePath: path, sessionID: self.sessionID)
                } catch {
                    guard !Task.isCancelled, !self.retired else { return }
                    // A retired writer for this path may still be draining to
                    // its next cancellation checkpoint; retry briefly instead
                    // of stranding this session in `.waiting` with no timer.
                    if case PersonalFileActionError.busy = error, self.gateRetries < 10 {
                        self.gateRetries += 1
                        self.state = .waiting
                        self.debounce?.cancel()
                        self.debounce = Task { [weak self] in
                            do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
                            guard let self, !self.retired else { return }
                            self.debounce = nil
                            await self.flush()
                        }
                        return
                    }
                    self.detail = StudioSaveDiagnostics.classify(error, isRemote: self.project.isRemote).detail
                    self.state = .waiting
                    return
                }
                do {
                    try await self.project.save(center: center)
                    center.studioWriteGate.end(ticket)
                    guard !Task.isCancelled, !self.retired, self.center === center else { return }
                    self.gateRetries = 0
                    self.observed = nil
                    if self.queued {
                        self.state = .waiting
                    } else {
                        self.dirtySinceSave = false
                        self.detail = nil
                        self.historyNotice = self.project.lastHistoryCapture.notice
                        self.state = .saved
                    }
                } catch {
                    center.studioWriteGate.end(ticket)
                    if Task.isCancelled || self.retired || self.center !== center { return }
                    if case PersonalContentError.changedDocument = error, self.queued, !retriedNewRevision {
                        retriedNewRevision = true
                        continue
                    }
                    let failure = StudioSaveDiagnostics.classify(error, isRemote: self.project.isRemote)
                    self.detail = failure.detail
                    self.state = failure.state
                    return
                }
            } while self.queued && self.center === center && !self.retired
        }
        writer = task
        await task.value
    }

    /// Keeps both versions after a conflict or unwritable original by saving
    /// the current Space working copy as an independent local project. The
    /// original file and its binding are never replaced.
    @discardableResult
    func saveWorkingCopy() async throws -> String {
        guard !retired, !savingCopy, let center else { throw PersonalFileActionError.busy }
        let format = ProfessionalFormat.output(project.record.kind)
        guard format != .building else { throw PersonalContentError.invalidProject }
        let scope = project.request.scope
        try scope.validate(center)
        savingCopy = true
        defer { savingCopy = false }
        let parent = project.isRemote ? "" : (project.request.relativePath as NSString).deletingLastPathComponent
        let stem = (project.request.name as NSString).deletingPathExtension
        var lastError: Error = CocoaError(.fileWriteFileExists)
        for _ in 0..<5 {
            try Task.checkCancellation()
            try scope.validate(center)
            let name = stem + "-" + UUID().uuidString.prefix(6)
            do {
                let path = try await WorkspaceProfessionalProject.create(
                    project.record, name: name, parent: parent, scope: scope, center: center, bindOriginal: false)
                detail = IDELanguageRunText.t(
                    "已保留两个版本。副本已保存到 \(path)，原工程未改动。",
                    "Both versions are kept. A copy was saved to \(path); the original is unchanged.")
                return path
            } catch let error as WorkspaceToolError {
                guard case .alreadyExists = error else { throw error }
                lastError = error
            } catch let error as CocoaError where error.code == .fileWriteFileExists {
                lastError = error
            }
        }
        throw lastError
    }

    /// Creates a restricted independent Space copy of this session's saved
    /// engineering work (with a shared CAD baseline where applicable) without
    /// rebinding or modifying the workspace original. Conflicted, waiting or
    /// failed sessions must resolve or use `saveWorkingCopy()` first.
    @discardableResult
    func createIndependentSpaceCopy(title: String? = nil,
                                    area: StudioDeliveryArea? = nil) async throws -> StudioProjectCopyService.CopyOutcome {
        guard !retired, let center else { throw PersonalFileActionError.busy }
        guard !savingCopy else { throw PersonalFileActionError.busy }
        savingCopy = true
        defer { savingCopy = false }
        await flush()
        try Task.checkCancellation()
        guard !retired, self.center === center else { throw CancellationError() }
        guard state == .saved, !hasUnsavedWork else {
            if state == .conflict { throw StudioSyncError.conflict }
            throw StudioCopyError.unsavedChanges
        }
        let id = project.record.id
        let location = try await PersonalContentService.shared.library().resolve(id)
        let outcome = try await StudioProjectCopyService.createCopy(
            from: location.record, directory: location.url, title: title, area: area) { [weak self] in
                guard let self, !self.retired, self.center === center,
                      let current = try? await PersonalContentService.shared.library().resolve(id),
                      current.url == location.url else { throw PersonalContentError.changedDocument }
            }
        NotificationCenter.default.post(name: Self.workCommitted, object: outcome.record.id)
        return outcome
    }

    /// Manually flushes pending edits and rebuilds a recovery point for the
    /// project's last actually saved revision. Conflicted/unwritable originals
    /// are never snapshotted as if they were ours; the caller can keep a copy.
    @discardableResult
    func rebuildRecoveryPoint() async throws -> StudioProjectHistory.CaptureResult {
        guard !retired, let center else { throw PersonalFileActionError.busy }
        await flush()
        try Task.checkCancellation()
        guard !retired, self.center === center else { throw CancellationError() }
        if state == .conflict { throw StudioSyncError.conflict }
        if state != .saved {
            throw FloeError.validationFailed(detail ?? state.title)
        }
        let result = try await StudioProjectHistory.rebuild(project, center: center)
        switch result {
        case .captured:
            historyNotice = nil
        case .alreadySaved:
            historyNotice = nil
        case .overLimit(let size, let limit):
            historyNotice = StudioHistoryCaptureStatus.overLimit(size: size, limit: limit).notice
        }
        return result
    }

    /// Surfaces a failed recovery action (such as saving a copy) without
    /// discarding the underlying conflict/failure state.
    func reportActionError(_ error: Error) {
        if state == .saved {
            historyNotice = StudioHistoryCaptureStatus.failed(StudioHistoryCaptureStatus.describe(error)).notice
        } else {
            detail = StudioSaveDiagnostics.classify(error, isRemote: project.isRemote).detail
        }
    }
}

extension WorkspaceCenter {
    func attachStudio(_ project: WorkspaceProfessionalProject) throws -> StudioProjectSession {
        try project.request.scope.validate(self)
        let path = project.request.relativePath
        if let existing = studioSessions[path] {
            if existing.project.record.id == project.record.id {
                if let recoveryError = project.recoveryError { existing.reportRecoveryError(recoveryError) }
                else if project.openedWithConflict && !existing.busy { existing.reportConflict() }
                else if project.recoveredChanges && existing.state == .saved { existing.schedule() }
                return existing
            }
            guard !existing.busy && !existing.presenting else { throw PersonalFileActionError.busy }
            // Never silently drop an unsaved non-conflicted session to make
            // room for another project at the same path.
            if existing.hasUnsavedWork && existing.state != .conflict {
                throw PersonalFileActionError.busy
            }
            existing.retire()
        }
        let session = StudioProjectSession(project, center: self)
        studioSessions[path] = session
        WorkspaceMoveBridge.shared.register(self, id: moveHandlerID, rootURL: project.request.scope.root)
        if let recoveryError = project.recoveryError { session.reportRecoveryError(recoveryError) }
        else if project.openedWithConflict { session.reportConflict() }
        else if project.recoveredChanges { session.schedule() }
        return session
    }

    func flushStudioSessions() async {
        for session in Array(studioSessions.values) where session.presenting || session.hasUnsavedWork || session.state != .saved {
            await session.flush()
        }
    }
}

struct StudioSaveLabel: View {
    @ObservedObject var session: StudioProjectSession
    @State private var details = false
    var body: some View {
        Button { details = true } label: {
            Label(session.state.title, systemImage: session.state.icon)
                .font(.caption).lineLimit(1).padding(.horizontal, 10).padding(.vertical, 6)
                .background(.regularMaterial, in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("studio.save.status")
        .alert(session.state.title, isPresented: $details) {
            if session.state == .failed || session.state == .waiting {
                Button(IDELanguageRunText.t("重试", "Retry")) { Task { await session.flush() } }
            }
            if session.state == .conflict || session.state == .failed {
                Button(IDELanguageRunText.t("另存副本", "Save a Copy")) {
                    Task {
                        do { _ = try await session.saveWorkingCopy() }
                        catch { session.reportActionError(error) }
                    }
                }
                .disabled(session.savingCopy)
            }
            if session.state == .saved, session.historyNotice != nil {
                Button(IDELanguageRunText.t("重试恢复点", "Retry Recovery Point")) {
                    Task {
                        do { _ = try await session.rebuildRecoveryPoint() }
                        catch { session.reportActionError(error) }
                    }
                }
                Button(IDELanguageRunText.t("另存副本", "Save a Copy")) {
                    Task {
                        do { _ = try await session.saveWorkingCopy() }
                        catch { session.reportActionError(error) }
                    }
                }
                .disabled(session.savingCopy)
            }
            Button(IDELanguageRunText.t("关闭", "Close"), role: .cancel) {}
        } message: {
            Text(session.detail ?? session.historyNotice ?? session.project.request.name)
        }
    }
}
#endif

#if canImport(UIKit)
struct StudioFileWarning: View {
    @ObservedObject var session: StudioProjectSession
    var body: some View {
        if session.state != .saved {
            StudioSaveLabel(session: session).labelStyle(.iconOnly)
        }
    }
}

struct StudioFileBadge: View {
    let path: String
    let scope: WorkspaceFileActionScope?
    let format: ProfessionalFormat
    @State private var image: UIImage?
    @State private var kind: PersonalContentKind?
    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable().scaledToFill().frame(width: 26, height: 26)
                    .clipShape(RoundedRectangle(cornerRadius: 5))
            } else {
                Image(systemName: (kind ?? format.kind)?.systemImage ?? "doc.badge.gearshape")
            }
        }.accessibilityLabel((kind ?? format.kind)?.title ?? IDELanguageRunText.t("专业工程", "Project"))
        .task(id: path + (scope?.workspaceID.uuidString ?? "")) {
            image = nil
            kind = nil
            guard let scope, let record = await WorkspaceProfessionalProject.previewRecord(scope, path: path) else { return }
            kind = record.kind
            let service = PersonalContentPreviewService.shared
            guard let request = try? await service.request(for: record, maximumPixelSize: 96),
                  let preview = try? await service.preview(request), !Task.isCancelled,
                  case .image(let data) = preview.content else { return }
            image = UIImage(data: data)
        }
    }
}
#endif
