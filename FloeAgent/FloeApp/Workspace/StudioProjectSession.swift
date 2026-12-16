// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import FloeTools
import FloeWorkspace
import SwiftUI
import Combine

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

    @Published private(set) var state: State = .saved
    @Published private(set) var detail: String?
    let project: WorkspaceProfessionalProject
    weak var center: WorkspaceCenter?
    private var debounce: Task<Void, Never>?
    private var writer: Task<Void, Never>?
    private var queued = false
    private var listeners = Set<AnyCancellable>()
    private var observed: String?
    private var checking = false
    private(set) var presenting = false
    var busy: Bool { writer != nil || project.saving }
    init(_ project: WorkspaceProfessionalProject, center: WorkspaceCenter) {
        self.project = project
        self.center = center
        for name in [Notification.Name.floeStudioDocumentDidChange, .init("FloeStudioWorkCommitted")] {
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
                        guard let self, self.state == .waiting, self.debounce == nil, !self.busy else { return }
                        await self.flush()
                    } }.store(in: &listeners)
            }
        }
        NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)
            .sink { @Sendable [weak self] _ in Task { @MainActor in
                guard let self, self.presenting || self.state == .waiting else { return }
                await self.flush()
            } }.store(in: &listeners)
    }

    func reportConflict() {
        debounce?.cancel()
        debounce = nil
        state = .conflict
        detail = StudioSyncError.conflict.localizedDescription
    }
    func begin() { presenting = true }
    func end() async {
        presenting = false
        await flush()
    }
    func retire() {
        debounce?.cancel()
        listeners.removeAll()
        center = nil
    }

    /// Some native sessions commit without posting a library notification.
    /// Inspect their saved revision only while presented and never overlap probes.
    func probe() async {
        guard !checking, !busy, state == .saved, let center,
              (try? project.request.scope.validate(center)) != nil else { return }
        checking = true
        defer { checking = false }
        guard let current = try? await project.revision(), !Task.isCancelled, !busy,
              current != project.binding.revision, current != observed else { return }
        observed = current
        schedule()
    }

    func schedule() {
        guard state != .conflict, center != nil else { return }
        if busy { queued = true; return }
        state = .waiting
        debounce?.cancel()
        debounce = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            self?.debounce = nil
            await self?.flush()
        }
    }

    func flush() async {
        debounce?.cancel()
        debounce = nil
        guard state != .conflict, let center else { return }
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
                do {
                    try await self.project.save(center: center)
                    self.observed = nil
                    self.detail = nil
                    self.state = .saved
                } catch {
                    if case PersonalContentError.changedDocument = error, self.queued, !retriedNewRevision {
                        retriedNewRevision = true
                        continue
                    }
                    self.detail = error.localizedDescription
                    if case StudioSyncError.conflict = error { self.state = .conflict }
                    else if case WorkspaceToolError.conflict = error { self.state = .conflict }
                    else if self.project.isRemote { self.state = .waiting }
                    else { self.state = .failed }
                    return
                }
            } while self.queued && self.center != nil
        }
        writer = task
        await task.value
    }
}

extension WorkspaceCenter {
    func attachStudio(_ project: WorkspaceProfessionalProject) throws -> StudioProjectSession {
        try project.request.scope.validate(self)
        let path = project.request.relativePath
        if let existing = studioSessions[path] {
            if existing.project.record.id == project.record.id {
                if project.openedWithConflict && !existing.busy { existing.reportConflict() }
                else if project.recoveredChanges && existing.state == .saved { existing.schedule() }
                return existing
            }
            guard !existing.busy && !existing.presenting else { throw PersonalFileActionError.busy }
            existing.retire()
        }
        let session = StudioProjectSession(project, center: self)
        studioSessions[path] = session
        if project.openedWithConflict { session.reportConflict() }
        else if project.recoveredChanges { session.schedule() }
        return session
    }

    func flushStudioSessions() async {
        for session in Array(studioSessions.values) where session.presenting || session.state != .saved {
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
            Button(IDELanguageRunText.t("关闭", "Close"), role: .cancel) {}
        } message: {
            Text(session.detail ?? session.project.request.name)
        }
    }
}
#endif

#if canImport(UIKit)
/// Bounded local snapshots. Restoring always creates an independent project;
/// history never silently replaces a newer file or grants access to another root.
nonisolated enum StudioProjectHistory {
    struct Version: Identifiable, Sendable {
        let id: URL
        let date: Date
        let size: Int
    }
    private static func folder(_ id: UUID) throws -> URL {
        try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask,
                                    appropriateFor: nil, create: true).standardizedFileURL.resolvingSymlinksInPath()
            .appendingPathComponent("StudioHistory", isDirectory: true)
            .appendingPathComponent(id.uuidString, isDirectory: true)
    }
    static func purge(_ id: UUID) {
        if let url = try? folder(id) { try? FileManager.default.removeItem(at: url) }
    }
    static func versions(_ id: UUID) throws -> [Version] {
        let dir = try folder(id)
        guard FileManager.default.fileExists(atPath: dir.path) else { return [] }
        let urls = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
        return try urls.compactMap { url -> Version? in
            let meta = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey])
            guard meta.isRegularFile == true, meta.isSymbolicLink != true, let date = meta.contentModificationDate, let size = meta.fileSize else { return nil }
            return Version(id: url, date: date, size: size)
        }.sorted { $0.date > $1.date }
    }
    static func capture(_ request: WorkspaceFileDeletionRequest, owner: UUID) throws {
        guard request.metadata.size <= 128 << 20 else { return }
        let dir = try folder(owner)
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let target = dir.appendingPathComponent(request.metadata.sha256).appendingPathExtension(request.resolvedURL.pathExtension)
        guard !fm.fileExists(atPath: target.path) else { return }
        let temp = dir.appendingPathComponent("." + UUID().uuidString)
        defer { try? fm.removeItem(at: temp) }
        let source = try PersonalPreviewFile(root: request.scope.root, url: request.resolvedURL, maximumBytes: 128 << 20)
        guard try source.copy(to: temp, checkCancellation: { try Task.checkCancellation() }) == request.metadata.sha256 else { throw StudioSyncError.conflict }
        try fm.moveItem(at: temp, to: target)
        var bytes = 0
        for (index, file) in try versions(owner).enumerated() {
            bytes += file.size
            if index >= 5 || bytes > 256 << 20 { try fm.removeItem(at: file.id) }
        }
    }

    @MainActor static func recover(_ version: Version, project: WorkspaceProfessionalProject, center: WorkspaceCenter) async throws -> String {
        let request = project.request
        let owner = project.record.id
        let file = version.id
        let dir = try folder(owner)
        guard !project.isRemote, file.deletingLastPathComponent().standardizedFileURL == dir.standardizedFileURL,
              file.pathExtension == request.resolvedURL.pathExtension else { throw PersonalContentError.changedDocument }
        let digest = file.deletingPathExtension().lastPathComponent
        let name = (request.name as NSString).deletingPathExtension + "-" + UUID().uuidString.prefix(6) + "." + file.pathExtension
        let parent = (request.relativePath as NSString).deletingLastPathComponent
        let path = parent.isEmpty ? name : parent + "/" + name
        try request.scope.validate(center)
        guard let service = center.fileService, !center.isCloudWorkspacePath(path), !center.isNetworkWorkspacePath(path) else { throw WorkspaceFileDeletionError.external }
        let token = CancellationToken()
        let observation = center.$currentWorkspace.dropFirst().sink { _ in token.cancel() }
        defer { observation.cancel() }
        try await personalPreviewOffMain {
            let source = try PersonalPreviewFile(root: dir, url: file, maximumBytes: 128 << 20)
            try source.verifyHash(digest)
            _ = try service.importUserFile(from: file, to: path, expectedSHA256: digest, cancellation: token)
        }
        return path
    }
}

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
