// SPDX-License-Identifier: MPL-2.0
#if os(iOS)
import SwiftUI
import FloeCAD
import FloeBuildingProject
import FloeBuildingCAD
import FloeBuildingRecords
import FloeBuildingWorkspace

struct BuildingCornerPreview: Identifiable {
    let id = UUID()
    let mount: UUID
    let revision: Int
    let generation: String?
    let plan: CADBuildingCornerCopy
}

@MainActor extension BuildingEditorProjectSession {
    /// Called while the wall transaction is busy. Do not checkpoint the
    /// draft or publish to Space. Preserve the exact prior published generation.
    func protectHeightSource(title: String) async throws {
        guard busy, !closed, let generation = published?.generationID,
              workingCopy.baseGenerationID == generation else { throw BuildingRoomTopology.UpgradeIssue.backup }
        let source = repository
        do {
            let root = try BuildingProjectCopyStore.checkedPortableRoot(projectDirectory: projectDirectory)
            let url = try BuildingProjectCopyStore.uniqueURL(directory: root, stem: title,
                extension: BuildingProjectDocumentType.filenameExtension)
            let portable = try await Task.detached { try source.exportPortableCopy(to: url) }.value
            let receipt = BuildingProjectCopyReceipt(id: UUID(), kind: .building,
                title: url.deletingPathExtension().lastPathComponent, fileName: url.lastPathComponent,
                projectID: projectID, sourceGenerationID: portable.generationID, contentSHA256: portable.contentDigest,
                cadRevision: nil, byteCount: portable.totalByteCount, createdAt: Date(), losses: [])
            do {
                try Task.checkCancellation()
                guard !closed, generation == published?.generationID, portable.generationID == generation,
                      portable.projectID == projectID, try source.currentGeneration(verify: false)?.generationID == generation,
                      try BuildingProjectCopyStore.checkedPortableRoot(projectDirectory: projectDirectory) == root,
                      try verifiedPortableCopyURL(receipt) == url else { throw BuildingEditorProjectError.staleBuilding }
                try BuildingProjectCopyStore.append(receipt, projectDirectory: projectDirectory)
            } catch {
                if (try? verifiedPortableCopyURL(receipt)) == url { try? FileManager.default.removeItem(at: url) }
                throw error
            }
        } catch { throw BuildingRoomTopology.UpgradeIssue.backup }
    }

    func cornerPreview(_ mode: CADBuildingCornerCopy.Mode) throws -> BuildingCornerPreview? {
        guard !closed, !busy, furniture?.busy != true else { throw BuildingEditorProjectError.busy }
        if case .previousVersion = mode, state.schemaVersion != 1 {
            throw CabinetPositionError.previousVersion
        }
        guard let plan = try nativeDocument.previewBuildingCorners(mode) else { return nil }
        return .init(mount: mountID, revision: nativeDocument.buildingChangeCount,
                     generation: published?.generationID, plan: plan)
    }

    /// Never checkpoint the source. Stage from the verified published generation,
    /// rebuild and checkpoint in a second mount, then use the normal copy index.
    func saveCornerCopy(_ preview: BuildingCornerPreview, title: String) async throws -> BuildingProjectCopyReceipt {
        guard !busy, let generation = preview.generation else { throw BuildingEditorProjectError.busy }
        let plan = preview.plan
        if case .previousVersion = plan.mode, state.schemaVersion != 1 {
            throw CabinetPositionError.previousVersion
        }
        func check() throws {
            try Task.checkCancellation()
            guard !closed, mountID == preview.mount, !hasUnpublishedChanges, furniture?.busy != true,
                  nativeDocument.buildingChangeCount == preview.revision,
                  published?.generationID == generation, try repository.currentGeneration(verify: false)?.generationID == generation,
                  try nativeDocument.previewBuildingCorners(plan.mode) == plan else {
                throw BuildingEditorProjectError.staleBuilding
            }
        }
        try check()
        busy = true
        defer { busy = false }
        let fm = FileManager.default
        let temporary = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: temporary, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: temporary) }
        let source = repository
        let stage = temporary.appendingPathComponent("Project.floebuilding", isDirectory: true)
        let original = try await Task.detached { try source.exportPortableCopy(to: stage) }.value
        guard original.generationID == generation else { throw BuildingEditorProjectError.staleBuilding }
        try check()
        let copy = try await Self.open(at: stage, assetLibraryDirectory: temporary.appendingPathComponent("Library"))
        let output = copy.repository
        do {
            guard copy.projectID == projectID, copy.published?.generationID == generation,
                  copy.state == state, copy.recordsRevision == recordsRevision,
                  copy.state.wallRevision < Int.max else { throw BuildingEditorProjectError.staleBuilding }
            try check()
            let document = copy.nativeDocument
            try document.applyBuildingCornerCopy(plan, expectedChangeCount: document.buildingChangeCount)
            copy.state.wallRevision += 1
            copy.stateChanged = true
            try copy.refreshBuildingReferences()
            try await copy.checkpoint()
            var expected = state
            expected.wallRevision += 1
            expected.native.documentIdentity = copy.state.native.documentIdentity
            guard let identity = copy.state.native.building?.nativeIdentity else { throw BuildingEditorProjectError.missingIdentity }
            expected.native.building?.nativeIdentity = identity
            expected.native.updatedAtISO8601 = copy.state.native.updatedAtISO8601
            guard copy.state == expected, copy.recordsRevision == recordsRevision,
                  try document.building() == plan.result, try document.previewBuildingCorners(plan.mode) == nil,
                  !copy.hasUnpublishedChanges else { throw BuildingEditorProjectError.changedDuringCapture }
            try await copy.close()
        } catch {
            if !copy.closed { try? await copy.close() }
            throw error
        }
        try check()
        let directory = try BuildingProjectCopyStore.checkedPortableRoot(projectDirectory: projectDirectory)
        let destination = try BuildingProjectCopyStore.uniqueURL(directory: directory,
            stem: BuildingProjectCopyStore.sanitizedStem(title), extension: BuildingProjectDocumentType.filenameExtension)
        let portable = try await Task.detached { try output.exportPortableCopy(to: destination) }.value
        let losses = plan.mode == .join
            ? ["Only the wall joins were updated. The source project is unchanged."]
            : ["The copy uses original wall ends and fixed clear heights. Storey inheritance and ceiling drops are not retained."]
        let receipt = BuildingProjectCopyReceipt(id: UUID(), kind: .building,
            title: destination.deletingPathExtension().lastPathComponent, fileName: destination.lastPathComponent,
            projectID: projectID, sourceGenerationID: portable.generationID, contentSHA256: portable.contentDigest,
            cadRevision: nil, byteCount: portable.totalByteCount, createdAt: Date(), losses: losses)
        do {
            try check()
            _ = try verifiedPortableCopyURL(receipt)
            try BuildingProjectCopyStore.append(receipt, projectDirectory: projectDirectory)
        } catch {
            if (try? verifiedPortableCopyURL(receipt)) == destination { try? fm.removeItem(at: destination) }
            throw error
        }
        return receipt
    }
}

@MainActor extension BuildingEditorProjectSession {
    /// Read the portable index only. Never locate a backup by its display name.
    func recoveryCopies(mount: UUID) throws -> [BuildingProjectCopyReceipt] {
        guard !closed, mount == mountID else { throw BuildingEditorProjectError.staleBuilding }
        let index = try BuildingProjectCopyStore.loadIndex(projectDirectory: projectDirectory, portable: true)
        return index.copies.filter {
            $0.schemaVersion == 1 && $0.kind == .building && $0.projectID == projectID
        }.sorted { $0.createdAt > $1.createdAt }
    }

    /// The original receipt might already identify an edited Space project.
    /// Allocate a fresh Space ID only after identifying and verifying the original bytes.
    func recoverIntoSpace(_ original: BuildingProjectCopyReceipt, mount: UUID, title: String) async throws -> String {
        guard !busy, furniture?.busy != true, let publish = publishIndependentCopy else {
            throw BuildingProjectCopyError.unavailable("Open this project in Space to restore a copy.")
        }
        func sourceURL() throws -> URL {
            guard try recoveryCopies(mount: mount).contains(original) else {
                throw BuildingEditorProjectError.staleBuilding
            }
            let parent = try BuildingProjectCopyStore.checkedPortableRoot(projectDirectory: projectDirectory)
            let url = projectCopyURL(original)
            let attributes = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
            guard attributes.isSymbolicLink == false, attributes.isDirectory == true,
                  url.deletingLastPathComponent().standardizedFileURL == parent.standardizedFileURL,
                  url.resolvingSymlinksInPath().standardizedFileURL.deletingLastPathComponent().pathComponents ==
                    parent.resolvingSymlinksInPath().standardizedFileURL.pathComponents else {
                throw BuildingEditorProjectError.staleBuilding
            }
            return url
        }
        try Task.checkCancellation()
        let url = try sourceURL()
        busy = true
        defer { busy = false }
        let verified = try await Task.detached(priority: .userInitiated) {
            try BuildingProjectRepository.verifyPortableCopy(at: url)
        }.value
        try Task.checkCancellation()
        guard try sourceURL() == url, verified.projectID == projectID,
              verified.generationID == original.sourceGenerationID,
              verified.contentDigest == original.contentSHA256,
              verified.totalByteCount == original.byteCount else {
            throw BuildingEditorProjectError.staleBuilding
        }
        let name = BuildingProjectCopyStore.sanitizedStem(title)
        let independent = BuildingProjectCopyReceipt(id: UUID(), kind: .building, title: name,
            fileName: original.fileName, projectID: projectID, sourceGenerationID: verified.generationID,
            contentSHA256: verified.contentDigest, cadRevision: nil, byteCount: verified.totalByteCount,
            createdAt: Date(), losses: original.losses)
        try await publish(independent, url)
        return name
    }
}

@MainActor struct BuildingRecoveryCopiesSheet: View {
    let project: BuildingEditorProjectSession
    let mount: UUID
    let chinese: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var copies: [BuildingProjectCopyReceipt] = []
    @State private var choice: BuildingProjectCopyReceipt?
    @State private var loading = true
    @State private var working = false
    @State private var error: String?
    @State private var savedName: String?

    private func t(_ zh: String, _ en: String) -> String { chinese ? zh : en }
    private func stamp(_ date: Date) -> String { date.formatted(date: .abbreviated, time: .standard) }
    var body: some View {
        NavigationStack {
            List {
                if !name.isEmpty {
                    Section {
                        LabeledContent(t("当前工程", "Current project"), value: name)
                        Text(t("升级前的备份只含当时已保存的内容。另存不会覆盖当前稿。",
                               "A pre-upgrade backup contains the last saved version, without unsaved changes. Restoring creates a separate project."))
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                if loading { ProgressView() }
                if let savedName {
                    Section {
                        Label(t("已另存到空间", "Saved to Space"), systemImage: "checkmark.circle")
                        Text(savedName).textSelection(.enabled)
                        Text(t("当前稿仍在编辑。请先处理当前修改，再回到空间打开新工程。",
                               "Your draft is still open. Finish editing it, then open the new project in Space."))
                    }
                } else {
                    if let error { Text(error).foregroundStyle(.red) }
                    if working { ProgressView(t("正在核对并另存…", "Verifying and saving…")) }
                    if !loading && error == nil && copies.isEmpty {
                        Text(t("还没有工程备份或副本。", "No backups or copies yet."))
                    }
                    if !copies.isEmpty {
                        if project.publishIndependentCopy == nil {
                            Text(t("此处无法添加到空间。请在 Floe 中打开本工程。", "Open this project in Floe to add a copy to Space."))
                        }
                        ForEach(copies) { copy in
                            Button { choice = copy } label: {
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(copy.title).font(.headline)
                                    Text(stamp(copy.createdAt)).font(.subheadline).foregroundStyle(.secondary)
                                    Label(t("另存到空间…", "Save to Space…"), systemImage: "plus.square.on.square")
                                }.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            }
                            .disabled(working || project.publishIndependentCopy == nil)
                            .accessibilityIdentifier("building.backups.restore")
                        }
                    }
                }
            }
            .navigationTitle(t("工程备份与副本", "Backups & Copies"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(t("完成", "Done")) { dismiss() }.disabled(working)
                }
            }
            .task {
                defer { loading = false }
                do {
                    let records = try await project.recordsSnapshot()
                    try Task.checkCancellation()
                    copies = try project.recoveryCopies(mount: mount)
                    name = records.project.name
                } catch {
                    self.error = t("无法读取工程副本，请重新打开工程。", "Reopen this project to check its copies.")
                }
            }
            .alert(t("另存为独立工程？", "Save as a new project?"),
                   isPresented: Binding(get: { choice != nil }, set: { if !$0 { choice = nil } }),
                   presenting: choice) { receipt in
                Button(t("另存到空间", "Save to Space")) { restore(receipt) }
                Button(t("取消", "Cancel"), role: .cancel) {}
            } message: { receipt in
                Text(name + "\n" + receipt.title + "\n" + stamp(receipt.createdAt) + "\n" +
                     t("原备份与当前稿均保留。", "Both the backup and your current draft will be kept."))
            }
            .onChange(of: project.mountID) { _, current in if current != mount { dismiss() } }
            .interactiveDismissDisabled(working)
        }
    }
    private func restore(_ receipt: BuildingProjectCopyReceipt) {
        guard !working, savedName == nil else { return }
        working = true
        error = nil
        let title = t("恢复 · ", "Restored · ") + stamp(receipt.createdAt) + " · " + name
        Task { @MainActor in
            defer { working = false }
            do { savedName = try await project.recoverIntoSpace(receipt, mount: mount, title: title) }
            catch {
                self.error = t("未能核实或另存副本。请检查备份和存储空间，当前稿未被覆盖。",
                               "Could not verify or save this copy. Check the backup and available storage. Your draft was not replaced.")
            }
        }
    }
}

@MainActor struct BuildingCornerSheet: View {
    let project: BuildingEditorProjectSession
    let preview: BuildingCornerPreview
    let chinese: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var working = false
    @State private var status: String?
    @State private var saved = false
    private func t(_ zh: String, _ en: String) -> String { chinese ? zh : en }
    private var join: Bool { preview.plan.mode == .join }
    private var title: String { join ? t("更新墙角", "Update wall corners") : t("旧版副本", "Previous-version copy") }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(t("仅修改新副本。原工程保持打开，原件不变。", "Only the new copy changes. The original stays open and unchanged."))
                    if join {
                        Text(t("只调整相接的墙角，不会自动补缝或创建房间。如有缝隙，请打开新副本，在二维平面选中墙体，拖动端点对齐。",
                               "Only corners where walls meet are adjusted. This won’t close gaps or create rooms. To close a gap, open the new copy in 2D Plan, select a wall and drag its endpoint into place."))
                    } else {
                        Text(t("恢复旧墙端，净高改为固定值。副本不保留跟随层高和吊顶下吊。", "Restore original wall ends and use fixed clear heights. The copy loses storey links and ceiling drops."))
                    }
                }
                if !preview.plan.changedWalls.isEmpty {
                    Section(t("墙带示意 · 虚线为原始轮廓", "Wall footprints · dashed outlines show the original")) {
                        ForEach(preview.plan.source.storeys) { floor in
                            let walls = preview.plan.source.elements.filter { $0.storeyID == floor.id && $0.kind == .wall }
                            let count = walls.filter { preview.plan.changedWalls.contains($0.id) }.count
                            if count > 0 {
                                Text(floor.name + " · " + t("\(count) 面墙", "\(count) walls"))
                                footprint(walls).frame(height: 190)
                            }
                        }
                    }
                }
                if let status { Text(status) }
                if !saved {
                    if project.hasUnpublishedChanges || preview.generation == nil {
                        Text(t("请先保存当前工程，再重新预览。", "Save the project, then reopen the preview."))
                    } else {
                        Button(t("确认并另存副本", "Save a new copy"), action: save)
                            .disabled(working).accessibilityIdentifier("building.corners.confirm")
                    }
                }
                if working { ProgressView() }
            }
            .navigationTitle(title).navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) {
                Button(saved ? t("完成","Done") : t("取消","Cancel")) { dismiss() }.disabled(working)
            } }
            .interactiveDismissDisabled(working)
        }
    }

    private func save() {
        guard !working, !saved else { return }
        working = true
        Task { @MainActor in
            defer { working = false }
            do {
                let receipt = try await project.saveCornerCopy(preview, title: preview.plan.source.name + " · " + title)
                saved = true
                do {
                    try await project.publishSavedCopy(receipt)
                    status = t("已保存副本 ", "Saved copy ") + receipt.title
                } catch {
                    status = t("副本已保存在工程内，未添加到空间。", "Copy saved locally but not added to Space.")
                }
            } catch {
                status = t("未完成转换。请检查工程和可用空间，重新预览。", "Conversion incomplete. Check the project and available space, then reopen the preview.")
            }
        }
    }

    private func footprint(_ walls: [CADBuildingElement]) -> some View {
        let joints = CADWallJoints(walls)
        let target = join
        let changes = preview.plan.changedWalls
        return Canvas { context, size in
            let x = walls.flatMap { [$0.a[0],$0.b[0]] }, y = walls.flatMap { [$0.a[1],$0.b[1]] }
            guard let x0 = x.min(), let x1 = x.max(), let y0 = y.min(), let y1 = y.max() else { return }
            let pad = (walls.map(\.thicknessMM).max() ?? 1) * 2
            let s = min(Double(size.width)/(x1-x0+pad), Double(size.height)/(y1-y0+pad))
            func point(_ p: [Double]) -> CGPoint {
                CGPoint(x: size.width/2 + (p[0]-(x0+x1)/2)*s, y: size.height/2 - (p[1]-(y0+y1)/2)*s)
            }
            for prior in [false,true] {
                for wall in walls {
                    let run = (prior != target) ? joints.runs[wall.id] : nil
                    let a = point(run?.a ?? wall.a), b = point(run?.b ?? wall.b)
                    var line = Path()
                    line.move(to:a); line.addLine(to:b)
                    let body = line.strokedPath(StrokeStyle(lineWidth: s*wall.thicknessMM, lineCap: .butt))
                    if prior {
                        context.stroke(body, with: .color(.primary), style: .init(lineWidth: 1, dash: [3,2]))
                    } else {
                        context.fill(body, with: .color(changes.contains(wall.id) ? .accentColor : .secondary))
                    }
                }
            }
        }
    }
}
#endif
