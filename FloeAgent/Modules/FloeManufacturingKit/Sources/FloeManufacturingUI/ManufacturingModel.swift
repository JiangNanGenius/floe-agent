// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit) || os(macOS)
import Foundation
import Observation
import FloeManufacturingCore
import FloeManufacturingNC
import FloeNCProgram

public enum FloeManufacturingUIStrings {
    private static let localizerLock = NSLock()
    nonisolated(unsafe) private static var installedLocalizer: (@Sendable (String, String) -> String)?

    public static var localizer: (@Sendable (String, String) -> String)? {
        get { localizerLock.withLock { installedLocalizer } }
        set { localizerLock.withLock { installedLocalizer = newValue } }
    }
}

func L(_ zh: String, _ en: String) -> String {
    if let localizer = FloeManufacturingUIStrings.localizer { return localizer(zh, en) }
    return Locale.preferredLanguages.first?.hasPrefix("zh") == true ? zh : en
}

func prefersChinese() -> Bool { L("中文", "en") == "中文" }

@MainActor @Observable public final class ManufacturingModel {
    public enum State: Equatable { case prepared, running, cancelling, completed, cancelled, failed }
    public var study: ManufacturingStudy {
        didSet {
            // Inline controls and assistant edits share this boundary. A view
            // update is too late to fence an in-flight operation.
            if oldValue != study { invalidate() }
        }
    }
    /// A synchronous guard for exports and restored results. The CAD host
    /// grants it only after checking the actual geometry for this revision.
    public var isLiveSourceCurrent: (@MainActor () -> Bool)?
    public var requiresSourceUpdate: Bool { isLiveSourceCurrent?() == false }
    private func requireCurrentGeometry() throws {
        guard !requiresSourceUpdate else { throw ManufacturingError.stale }
    }
    public var prepareResearch: (@MainActor (ManufacturingResearchFamily) async throws -> Void)?
    public var validateLiveSource: (@MainActor () async throws -> Void)?
    public private(set) var artifact: ManufacturingArtifact?
    /// Exact study bound to the last verified saved result. Retained after
    /// edits invalidate `artifact` so review can diff current against saved.
    public private(set) var lastSavedStudy: ManufacturingStudy?
    private var previousVerifiedStudy: ManufacturingStudy?
    /// Drafts compare against the saved result. A freshly calculated result
    /// compares against its predecessor, even after closing the document.
    public var deliveryBaseline: ManufacturingStudy? {
        study == lastSavedStudy ? (previousVerifiedStudy ?? lastSavedStudy) : lastSavedStudy
    }
    public private(set) var state: State = .prepared
    private var verifyingResult = false
    public private(set) var progress = 0.0
    public private(set) var phase = ""
    public private(set) var notice = ""
    public private(set) var diagnostic = ""
    public var replay = 1.0
    public var showPaths = true
    public var showFixtures = true
    public var smoothStock = true
    public var showAssembly = true
    public var showReference = true
    public let directory: URL
    /// The host supplies its existing file-owner lease. The manufacturing
    /// component has no workspace filesystem or environment-selection policy.
    public var storageLeaseProvider: (@MainActor () throws -> AnyObject)? {
        didSet { researchStorage?.storageLeaseProvider = storageLeaseProvider }
    }
    @ObservationIgnored private var researchStorage:ManufacturingResearchSessions?
    public var researchSessions:ManufacturingResearchSessions {
        if let researchStorage { return researchStorage }
        let value = ManufacturingResearchSessions(directory:directory,ownerDocumentID:study.source.documentID)
        value.storageLeaseProvider = storageLeaseProvider;researchStorage = value;return value
    }
    public func attachResearchSessions(_ value:ManufacturingResearchSessions) throws {
        try value.requireOwner(directory:directory,documentID:study.source.documentID)
        if let existing = researchStorage,existing !== value {
            guard !existing.isBusy else { throw ManufacturingError.stale }
            existing.release()
        }
        researchStorage = value;value.storageLeaseProvider = storageLeaseProvider
    }
    public var hasActiveResearchWork:Bool { researchStorage?.isBusy == true }
    private let service: ManufacturingService
    private(set) var generation = UUID()
    private var calculation: Task<Void,Never>?

    public init(directory: URL, service: ManufacturingService = .init(), initialStudy: ManufacturingStudy? = nil) {
        self.directory = directory; self.service = service
        study = initialStudy ?? .shaft()
        if initialStudy == nil { study.name = L("阶梯轴","Stepped shaft") }
        do {
            let draft = directory.appendingPathComponent("draft.json")
            let hasDraft = FileManager.default.fileExists(atPath: draft.path)
            if hasDraft {
                guard (try draft.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? Int.max) <= ManufacturingArchive.draftByteLimit else {
                    throw ManufacturingError.invalid("draft file budget")
                }
                let data = try Data(contentsOf: draft)
                guard data.count <= ManufacturingArchive.draftByteLimit else { throw ManufacturingError.invalid("draft file budget") }
                let restored = try JSONDecoder().decode(ManufacturingStudy.self, from: data)
                try restored.validate(requireOperations: false)
                study = restored
            }
            let archive = directory.appendingPathComponent("latest.floemanufacturing")
            if FileManager.default.fileExists(atPath: archive.path) {
                let (saved, result, previous) = try ManufacturingArchive.openWithHistory(archive)
                previousVerifiedStudy = previous
                lastSavedStudy = saved
                if !hasDraft { study = saved }
                if try study.fingerprint() == saved.fingerprint() {
                    artifact = result; state = .completed; progress = 1
                }
            }
        } catch {
            diagnostic = error.localizedDescription
            notice = L("部分保存资料未能载入，请查看详情","Some saved data could not be loaded; see details")
        }
    }
    public func saveDraft() throws {
        let lease = try storageLeaseProvider?(); defer { withExtendedLifetime(lease) {} }
        try study.validate(requireOperations: false)
        try ManufacturingArchive.writeVerified(study.encoded(), to: directory.appendingPathComponent("draft.json"),
                                               limit: ManufacturingArchive.draftByteLimit)
    }
    public func replaceStudy(_ proposed: ManufacturingStudy, expectedFingerprint: String) throws {
        let lease = try storageLeaseProvider?(); defer { withExtendedLifetime(lease) {} }
        guard !isBusy else { throw ManufacturingError.invalid("calculation is running") }
        guard try study.fingerprint() == expectedFingerprint else { throw ManufacturingError.stale }
        try proposed.validate(requireOperations: false)
        try ManufacturingArchive.writeVerified(proposed.encoded(), to: directory.appendingPathComponent("draft.json"),
                                               limit: ManufacturingArchive.draftByteLimit)
        study = proposed
    }
    public func calculateAndWait() async throws -> ManufacturingArtifact {
        guard !isBusy else { throw ManufacturingError.invalid("calculation is running") }
        try Task.checkCancellation()
        calculate()
        let token = generation
        let pending = calculation
        await withTaskCancellationHandler { await pending?.value } onCancel: {
            Task { @MainActor in if self.generation == token { self.cancel() } }
        }
        try Task.checkCancellation()
        guard token == generation else { throw ManufacturingError.stale }
        guard state == .completed, let artifact else {
            throw ManufacturingError.invalid(diagnostic.isEmpty ? status : diagnostic)
        }
        return artifact
    }
    public var isBusy: Bool { state == .running || state == .cancelling }
    public var archiveURL: URL { directory.appendingPathComponent("latest.floemanufacturing") }
    public var status: String {
        switch state {
        case .prepared: return L("准备就绪","Ready")
        case .running: return verifyingResult ? L("正在核对结果","Verifying result") : L("正在计算","Calculating")
        case .cancelling: return L("正在停止","Stopping")
        case .completed: return L("计算完成","Completed")
        case .cancelled: return L("已取消","Cancelled")
        case .failed: return L("未能完成计算","Unable to calculate")
        }
    }
    public func select(_ index: Int) {
        invalidate()
        switch index {
        case 8: study = .turnMillCAM(); study.name = L("单主轴车铣工序","Single-spindle turn-mill operations")
        case 7: study = .selectedTurning(); study.name = L("可选车削工序","Selected turning operations")
        case 6: study = .surfaceCAM(); study.name = L("曲面栅格","Surface raster")
        case 5: study = .featureCAM(); study.name = L("多工序方料","Multi-operation block")
        case 4: study = .cuttingSpeedExample(); study.name = L("恒线速车削","CSS turning")
        case 3: study = .holderInterference(); study.name = L("刀柄干涉例","Holder interference example")
        case 2: study = .fiveAxis(); study.name = L("A/C 五轴轨迹","A/C five-axis motion")
        default: study = .shaft(milled:index == 1); study.name = index == 1 ? L("车铣件","Turn-mill part") : L("阶梯轴","Stepped shaft")
        }
    }
    public func invalidate() {
        generation = UUID(); calculation?.cancel(); calculation = nil
        artifact = nil; state = .prepared; verifyingResult = false; progress = 0; phase = ""; notice = ""; diagnostic = ""; replay = 1
    }
    public func calculate() {
        guard !isBusy else { return }
        let storageLease: AnyObject?
        do {
            try requireCurrentGeometry()
            try study.validate()
            try saveDraft()
            storageLease = try storageLeaseProvider?()
        } catch {
            state = .failed
            report(error)
            return
        }
        generation = UUID(); let token = generation, frozen = study
        artifact = nil; state = .running; verifyingResult = false; progress = 0; notice = ""; diagnostic = ""; replay = 1
        let service = self.service
        calculation = Task { [weak self] in
            defer { withExtendedLifetime(storageLease) {} }
            do {
                let result = try await service.calculate(frozen) { [weak self] fraction,phase in
                    Task { @MainActor [weak self] in
                        guard let self, self.generation == token, self.state == .running else { return }
                        self.progress = max(self.progress,fraction); self.phase = phase
                    }
                }
                guard let self, self.generation == token else { return }
                try Task.checkCancellation()
                self.verifyingResult = true
                let previous = self.deliveryBaseline
                let (prepared, retained) = try await Task.detached(priority:.userInitiated) {
                    try ManufacturingArchive.prepareWithHistory(study: frozen, artifact: result, previous: previous)
                }.value
                guard self.generation == token else { return }
                try Task.checkCancellation()
                // The CAD owner may have changed while the native worker ran.
                try await self.validateLiveSource?()
                guard self.generation == token else { return }
                try Task.checkCancellation()
                guard result.inputSHA256 == (try self.study.fingerprint()) else { throw ManufacturingError.stale }
                try self.commitResult(prepared)
                self.previousVerifiedStudy = retained
                self.lastSavedStudy = frozen
                self.artifact = result
                self.progress = 1
                self.verifyingResult = false
                self.state = .completed
                self.calculation = nil
            } catch {
                guard let self, self.generation == token else { return }
                if Task.isCancelled || (error as? ManufacturingError).map({ if case .cancelled = $0 { true } else { false } }) == true {
                    self.state = .cancelled
                } else { self.state = .failed; self.report(error) }
                self.calculation = nil
            }
        }
    }
    public func cancel() { guard isBusy else { return }; state = .cancelling; calculation?.cancel() }
    private func commitResult(_ prepared: Data) throws {
        try requireCurrentGeometry()
        let lease = try storageLeaseProvider?()
        defer { withExtendedLifetime(lease) {} }
        try ManufacturingArchive.writeVerified(prepared,to:archiveURL,limit:ManufacturingArchive.archiveByteLimit)
        diagnostic = ""
        notice = L("已保存并核对结果", "Result saved and verified")
    }

    public func save() {
        do {
            guard let artifact, !isBusy else { throw ManufacturingError.stale }
            try commitResult(ManufacturingArchive.prepare(study: study, artifact: artifact, previous: deliveryBaseline))
        } catch { report(error) }
    }

    public func reopen() {
        do {
            try requireCurrentGeometry()
            guard !isBusy else { throw ManufacturingError.stale }
            let lease = try storageLeaseProvider?()
            defer { withExtendedLifetime(lease) {} }
            let (saved, output, previous) = try ManufacturingArchive.openWithHistory(archiveURL)
            if validateLiveSource != nil {
                guard saved.source.documentID == study.source.documentID,
                      saved.source.contentSHA256 == study.source.contentSHA256,
                      saved.cam?.partMesh == study.cam?.partMesh else { throw ManufacturingError.stale }
            }
            try replaceStudy(saved, expectedFingerprint: study.fingerprint())
            install(saved, output, previous)
            notice = L("已重新打开保存结果","Saved result reopened")
        } catch { report(error) }
    }
    public func load(_ url: URL) {
        guard !isBusy, validateLiveSource == nil else { report(ManufacturingError.stale); return }
        let access = url.startAccessingSecurityScopedResource(); defer { if access { url.stopAccessingSecurityScopedResource() } }
        do {
            if url.pathExtension.lowercased() == "json" {
                guard (try url.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? Int.max) <= 32_000_000 else { throw ManufacturingError.invalid("input file budget") }
                let input = try JSONDecoder().decode(ManufacturingStudy.self,from:Data(contentsOf:url)); try input.validate(requireOperations:false)
                invalidate(); study = input; notice = L("工件已加载","Workpiece loaded")
            } else { let (input, output, previous) = try ManufacturingArchive.openWithHistory(url); install(input, output, previous) }
        } catch { diagnostic = error.localizedDescription; notice = L("文件未加载，当前工件已保留","File not loaded; current workpiece retained") }
    }
    private func install(_ study: ManufacturingStudy, _ artifact: ManufacturingArtifact, _ previous: ManufacturingStudy?) {
        previousVerifiedStudy = previous
        invalidate(); self.study = study; self.lastSavedStudy = study; self.artifact = artifact; state = .completed; progress = 1
    }
    public func exportGCode(options: ManufacturingNCOptions? = nil,
                            validateSource: (@MainActor () async throws -> Void)? = nil) async throws -> URL {
        let original = study, epoch = generation
        guard let artifact, !isBusy else { throw ManufacturingError.stale }
        let folder = directory.appendingPathComponent("nc", isDirectory: true)
        let settings = folder.appendingPathComponent("post-options.json")
        let selected: ManufacturingNCOptions
        if let options {
            selected = options
        } else if FileManager.default.fileExists(atPath: settings.path) {
            let values = try settings.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true,
                  let size = values.fileSize, size <= 32_768 else { throw ManufacturingError.invalid("post settings") }
            selected = try JSONDecoder().decode(ManufacturingNCOptions.self, from: Data(contentsOf: settings))
        } else {
            selected = .init()
        }
        let token = NCCancellation()
        let output = try await withTaskCancellationHandler {
            try await Task.detached(priority: .userInitiated) {
                try ManufacturingNCPost.generate(study: original, artifact: artifact, options: selected, cancellation: token)
            }.value
        } onCancel: { token.cancel() }
        try await (validateSource ?? validateLiveSource)?()
        try requireCurrentGeometry()
        try Task.checkCancellation()
        guard generation == epoch, try study.fingerprint() == output.receipt.sourceInputSHA256 else {
            throw ManufacturingError.stale
        }
        let lease = try storageLeaseProvider?()
        defer { withExtendedLifetime(lease) {} }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let stem = "post-" + output.receipt.canonicalSHA256
        let url = folder.appendingPathComponent(stem + ".nc")
        let receipt = try NCArchive.encoder.encode(output.receipt)
        let settingsData = try NCArchive.encoder.encode(selected)
        guard settingsData.count <= 32_768 else { throw ManufacturingError.invalid("post settings") }
        try ManufacturingArchive.writeVerified(receipt, to: folder.appendingPathComponent(stem + "-receipt.json"), limit: ManufacturingArchive.archiveByteLimit)
        if options != nil { try ManufacturingArchive.writeVerified(settingsData, to: settings, limit: 32_768) }
        try ManufacturingArchive.writeVerified(Data(output.source.utf8), to: url, limit: ManufacturingArchive.archiveByteLimit)
        return url
    }

    public func exportResult() throws -> URL {
        try requireCurrentGeometry()
        guard let artifact, !isBusy else { throw ManufacturingError.stale }
        try commitResult(ManufacturingArchive.prepare(study: study, artifact: artifact, previous: deliveryBaseline))
        return archiveURL
    }
    public func export(stl: Bool) throws -> URL {
        try requireCurrentGeometry()
        let lease = try storageLeaseProvider?(); defer { withExtendedLifetime(lease) {} }
        guard let artifact, artifact.inputSHA256 == (try study.fingerprint()) else { throw ManufacturingError.stale }
        let data = try (stl ? ManufacturingArchive.stl(artifact.result) : ManufacturingArchive.toolpath(artifact.result))
        let url = directory.appendingPathComponent(stl ? "remaining-stock.stl" : "toolpath.json")
        try ManufacturingArchive.writeVerified(data, to: url, limit: ManufacturingArchive.archiveByteLimit)
        notice = stl ? L("STL 已导出","STL exported") : L("刀路已导出","Toolpath exported")
        return url
    }
    public func exportStudy() throws -> URL {
        try requireCurrentGeometry()
        let lease = try storageLeaseProvider?(); defer { withExtendedLifetime(lease) {} }
        try study.validate(requireOperations:false)
        let url = directory.appendingPathComponent("manufacturing-study.json")
        try ManufacturingArchive.writeVerified(study.encoded(), to: url, limit: ManufacturingArchive.draftByteLimit)
        notice = L("工艺单已导出","Process sheet exported")
        return url
    }
    // MARK: CAM review, templates, batch edits and sequence invalidation

    /// Builds a deterministic review report for the live study or an
    /// unapplied editor draft. Review remains available while CAD sync is
    /// required, and explicitly records that state instead of hiding it.
    public func camReviewReport(for proposed: ManufacturingStudy? = nil,
                                baseline: ManufacturingStudy? = nil,
                                generatedAt: Date = Date()) throws -> CAMReviewReport {
        let candidate = proposed ?? study
        let reference = baseline ?? lastSavedStudy
        // Pass the same-study artifact even when stale so the report records
        // the explicit staleArtifact finding instead of hiding its existence.
        let candidateArtifact = candidate.id == study.id ? artifact : nil
        return try CAMReviewReport.build(study: candidate, baseline: reference, artifact: candidateArtifact,
                                         sourceNeedsUpdate: requiresSourceUpdate, generatedAt: generatedAt)
    }

    @discardableResult
    public func exportCAMReviewReport(format: CAMReviewReportFormat = .markdown,
                                      for proposed: ManufacturingStudy? = nil,
                                      baseline: ManufacturingStudy? = nil,
                                      generatedAt: Date = Date()) throws -> URL {
        let report = try camReviewReport(for: proposed, baseline: baseline, generatedAt: generatedAt)
        let data: Data
        switch format {
        case .json: data = try report.encoded()
        case .markdown: data = Data(report.markdown(zh: prefersChinese()).utf8)
        }
        let url = directory.appendingPathComponent("cam-review-report." + format.fileExtension)
        let lease = try storageLeaseProvider?(); defer { withExtendedLifetime(lease) {} }
        try ManufacturingArchive.writeVerified(data, to: url, limit: ManufacturingArchive.draftByteLimit)
        notice = L("复核报告已导出","Review report exported")
        return url
    }

    @discardableResult
    public func applyCAMBatchEdit(_ edit: CAMBatchEdit, operationIDs: Set<String>, expectedFingerprint: String) throws -> CAMBatchEdit.Result {
        guard !isBusy, !verifyingResult else { throw ManufacturingError.invalid("calculation is running") }
        guard try study.fingerprint() == expectedFingerprint else { throw ManufacturingError.stale }
        let result = try edit.apply(to: study, operationIDs: operationIDs)
        try replaceStudy(result.study, expectedFingerprint: expectedFingerprint)
        notice = L("已批量更新 \(result.changedOperationIDs.count) 道工序，请重新生成刀路。",
                   "Updated \(result.changedOperationIDs.count) operations. Regenerate toolpaths.")
        return result
    }

    /// Reordering changes material chronology. `replaceStudy` persists the new
    /// order and synchronously invalidates any in-flight or completed output.
    @discardableResult
    public func reorderCAMOperations(from: IndexSet, to: Int, expectedFingerprint: String) throws -> Bool {
        guard !isBusy, !verifyingResult else { throw ManufacturingError.invalid("calculation is running") }
        guard try study.fingerprint() == expectedFingerprint else { throw ManufacturingError.stale }
        let edited = try CAMSequenceEdit.moving(study, from: from, to: to)
        guard edited != study else { return false }
        try replaceStudy(edited, expectedFingerprint: expectedFingerprint)
        notice = L("工序顺序已调整，原刀路已失效。","Operation order changed; previous toolpaths were invalidated.")
        return true
    }

    @discardableResult
    public func moveCAMOperation(id: String, by offset: Int, expectedFingerprint: String) throws -> Bool {
        guard !isBusy, !verifyingResult else { throw ManufacturingError.invalid("calculation is running") }
        guard try study.fingerprint() == expectedFingerprint else { throw ManufacturingError.stale }
        let edited = try CAMSequenceEdit.moving(study, operationID: id, by: offset)
        guard edited != study else { return false }
        try replaceStudy(edited, expectedFingerprint: expectedFingerprint)
        notice = L("工序顺序已调整，原刀路已失效。","Operation order changed; previous toolpaths were invalidated.")
        return true
    }

    /// Block moves keep the selection's internal order. Like single reorders
    /// they persist through `replaceStudy`, which synchronously invalidates
    /// any in-flight or completed output; reopening the saved result undoes
    /// the draft change.
    @discardableResult
    public func moveCAMOperations(ids: Set<String>, by offset: Int, expectedFingerprint: String) throws -> Bool {
        guard !isBusy, !verifyingResult else { throw ManufacturingError.invalid("calculation is running") }
        guard try study.fingerprint() == expectedFingerprint else { throw ManufacturingError.stale }
        let edited = try CAMSequenceEdit.moving(study, operationIDs: ids, by: offset)
        guard edited != study else { return false }
        try replaceStudy(edited, expectedFingerprint: expectedFingerprint)
        notice = L("已整体移动 \(ids.count) 道工序，原刀路已失效。","Moved \(ids.count) operations together; previous toolpaths were invalidated.")
        return true
    }

    /// Copies land in one adjacent block with fresh identities; the same
    /// replace-and-invalidate boundary applies, and the returned IDs let the
    /// caller select the copies for immediate review or removal.
    @discardableResult
    public func duplicateCAMOperations(ids: Set<String>, expectedFingerprint: String) throws -> [String] {
        guard !isBusy, !verifyingResult else { throw ManufacturingError.invalid("calculation is running") }
        guard try study.fingerprint() == expectedFingerprint else { throw ManufacturingError.stale }
        let result = try CAMSequenceEdit.duplicating(study, operationIDs: ids)
        try replaceStudy(result.study, expectedFingerprint: expectedFingerprint)
        notice = L("已复制 \(ids.count) 道工序，原刀路已失效。","Duplicated \(ids.count) operations; previous toolpaths were invalidated.")
        return result.newOperationIDs
    }

    public func loadCAMTemplates() throws -> CAMOperationTemplateLibrary {
        try CAMOperationTemplateLibrary.load(from: CAMOperationTemplateLibrary.fileURL(in: directory))
    }
    @discardableResult
    public func saveCAMTemplate(_ template: CAMOperationTemplate) throws -> CAMOperationTemplateLibrary {
        let lease = try storageLeaseProvider?(); defer { withExtendedLifetime(lease) {} }
        var library = try loadCAMTemplates()
        try library.upsert(template)
        try library.save(to: CAMOperationTemplateLibrary.fileURL(in: directory))
        notice = L("工序模板已保存","Operation template saved")
        return library
    }
    @discardableResult
    public func deleteCAMTemplate(id: String) throws -> CAMOperationTemplateLibrary {
        let lease = try storageLeaseProvider?(); defer { withExtendedLifetime(lease) {} }
        var library = try loadCAMTemplates()
        library.remove(id: id)
        try library.save(to: CAMOperationTemplateLibrary.fileURL(in: directory))
        return library
    }
    @discardableResult
    public func applyCAMTemplate(_ template: CAMOperationTemplate, toolID: String,
                                 replacingOperationID: String? = nil, expectedFingerprint: String) throws -> String {
        guard !isBusy, !verifyingResult else { throw ManufacturingError.invalid("calculation is running") }
        guard try study.fingerprint() == expectedFingerprint else { throw ManufacturingError.stale }
        let edited = try study.applyingCAMTemplate(template, toolID: toolID, replacingOperationID: replacingOperationID)
        let insertedID = edited.cam?.operations.first { op in !(study.cam?.operations.contains { $0.id == op.id } ?? false) }?.id
        try replaceStudy(edited, expectedFingerprint: expectedFingerprint)
        notice = L("已应用工序模板，请核对尺寸并生成刀路。","Template applied. Review dimensions and generate toolpaths.")
        return insertedID ?? ""
    }

    public func report(_ error: Error) {
        diagnostic = error.localizedDescription
        switch error as? ManufacturingError {
        case .stale:
            notice = L("工件已更改，请核对当前模型和工序后重新计算。","The workpiece changed. Review the model and operations, then recalculate.")
        case .invalid("stock exceeds cell budget"):
            notice = L("毛坯网格过密。请在“毛坯与装夹”中调大采样单元边长。","The stock grid is too dense. Increase Sampling cell size in Stock and fixtures.")
        case .invalid("box stock bounds"), .invalid("box stock Z bounds"), .invalid("stock dimensions or resolution"):
            notice = L("请检查毛坯尺寸、上下边界和网格间距。","Check stock dimensions, bounds and grid spacing.")
        case .invalid("fixture bounds"):
            notice = L("请在“毛坯与装夹”中检查夹具范围。","Check the fixture bounds in Stock and fixtures.")
        case .invalid("box stock requires feature CAM; cylindrical turning/slot is unavailable"):
            notice = L("方料请使用铣削工序。车削或动力铣槽需要圆料。","Use milling operations for a block. Turning or live-tool slotting requires cylindrical stock.")
        case .archive:
            notice = L("文件未通过检查，请查看详情。","File verification failed. See details.")
        case .invalid("no operations"):
            notice = L("请先添加或启用一道工序。","Add or enable an operation first.")
        default:
            notice = L("操作未完成，请查看详情","Unable to finish. See details.")
        }
    }
}
#endif
