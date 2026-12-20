// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import FloeCore
import FloeCAD
import FloeManufacturingCore

nonisolated enum StudioDeliveryArea: String, Codable, Sendable, CaseIterable {
    case cad, cam, print, pcb
    static func choices(_ kind: PersonalContentKind) -> [Self] {
        switch kind {
        case .cad3D: [.cad, .print, .cam]
        case .cad2D: [.cad]
        case .electronics: [.pcb]
        case .printing: [.print]
        default: []
        }
    }
}

nonisolated struct StudioDeliveryRequest: Codable, Sendable, Equatable {
    let projectID: UUID
    let area: StudioDeliveryArea
    var boardID: UUID?
    var variant: String?
}

nonisolated struct StudioDeliveryReview: Codable, Sendable {
    let request: StudioDeliveryRequest
    let revision: String
    var findings: [StudioDeliveryFinding]
    var repairs: [String] = []
    var blocked: Bool { findings.contains { $0.severity == .blocker } }
    var automatic: String? {
        let blockers = findings.filter { $0.severity == .blocker }
        switch request.area {
        case .pcb: return findings.contains { $0.repair == "restoreModel" } ? "restoreModel" : nil
        case .print: return !blockers.isEmpty && blockers.allSatisfy { $0.repair == "slice" } ? "slice" : nil
        case .cam: return !blockers.isEmpty && blockers.allSatisfy { $0.repair == "calculate" } ? "calculate" : nil
        case .cad: return nil
        }
    }
}

nonisolated struct StudioDeliveryBatch: Codable, Identifiable, Sendable {
    struct Member: Codable, Identifiable, Sendable {
        enum Kind: String, Codable, Sendable { case file, report, archive }
        let kind: Kind
        let name: String
        let bytes: Int
        let sha256: String
        var id: String { kind.rawValue + "/" + name }
    }
    let id: UUID
    let date: Date
    let review: StudioDeliveryReview
    let draft: Bool
    let members: [Member]
    let operationKey: String?
    let inputRevision: String?

    static func root(_ project: UUID) throws -> URL {
        let cache = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .standardizedFileURL.resolvingSymlinksInPath()
        var root = cache
        for name in ["StudioDeliveries", project.uuidString] {
            root.appendPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            guard root.resolvingSymlinksInPath() == root else { throw PersonalContentError.invalidProject }
        }
        return root
    }

    static func load(_ project: UUID, id: UUID) throws -> Self {
        let base = try root(project)
        let source = try PersonalPreviewFile(root: base, url: base.appendingPathComponent(id.uuidString + "/receipt.json"),
                                             maximumBytes: 8 * 1_024 * 1_024)
        let batch = try JSONDecoder().decode(Self.self, from: source.data())
        guard batch.id == id, batch.review.request.projectID == project,
              batch.draft || !batch.review.blocked, batch.members.filter({ $0.kind == .archive }).count == 1,
              batch.members.filter({ $0.kind == .report }).count == 1 else { throw PersonalContentError.invalidProject }
        return batch
    }

    static func history(_ project: UUID, area: StudioDeliveryArea) throws -> [Self] {
        let contents = try FileManager.default.contentsOfDirectory(atPath: root(project).path)
        return contents.compactMap { UUID(uuidString: $0) }.compactMap { try? load(project, id: $0) }
            .filter { $0.review.request.area == area }.sorted { $0.date > $1.date }
    }

    func verified(_ member: Member) throws -> URL {
        guard !member.name.contains("/"), !["", ".", ".."].contains(member.name),
              members.contains(where: { $0.id == member.id && $0.sha256 == member.sha256 }) else {
            throw PersonalContentError.invalidProject
        }
        let root = try Self.root(review.request.projectID)
        let directory = member.kind == .file ? "files" : "package"
        let url = root.appendingPathComponent(id.uuidString).appendingPathComponent(directory).appendingPathComponent(member.name)
        let file = try PersonalPreviewFile(root: root, url: url, maximumBytes: member.bytes)
        guard file.identity.size == member.bytes else { throw PersonalContentError.changedDocument }
        try file.verifyHash(member.sha256)
        return url
    }
}

@MainActor final class StudioDeliveryCenter {
    static let shared = StudioDeliveryCenter()
    typealias Fence = @MainActor @Sendable () async throws -> Void
    enum Action: Sendable { case review, repair, deliver(draft: Bool) }
    struct Result: Sendable {
        var review: StudioDeliveryReview
        var batch: StudioDeliveryBatch?
    }
    private var active = Set<UUID>()

    func perform(_ action: Action, request: StudioDeliveryRequest, expected: String?, record: PersonalContentRecord,
                 directory: URL, operationKey: String? = nil, fence: @escaping Fence) async throws -> Result {
        let id = record.id
        guard request.projectID == id, StudioDeliveryArea.choices(record.kind).contains(request.area),
              request.area == .pcb || (request.boardID == nil && request.variant == nil),
              (request.variant?.utf8.count ?? 0) <= 128 else { throw PersonalContentError.invalidProject }
        guard active.insert(id).inserted else { throw PersonalFileActionError.busy }
        defer { active.remove(id) }
        let use = try PersonalLibraryFileActions.acquireUse(id: id, directory: directory)
        defer { use.release() }
        let job = Job(request: request, record: record, directory: directory, fence: fence)
        var review = try await job.inspect()
        if case .review = action { return Result(review: review) }
        if case .deliver(let draft) = action, let operationKey {
            let prior = try await personalPreviewOffMain {
                try StudioDeliveryBatch.history(id, area: request.area).first { $0.operationKey == operationKey }
            }
            if let prior {
                guard prior.review.request == request, prior.inputRevision == expected,
                      prior.review.revision == review.revision, prior.draft == draft,
                      prior.review.findings == review.findings else { throw PersonalContentError.changedDocument }
                try await personalPreviewOffMain {
                    for member in prior.members { _ = try prior.verified(member) }
                }
                try await job.check(review.revision)
                return Result(review: prior.review, batch: prior)
            }
        }
        guard expected == review.revision else { throw PersonalContentError.changedDocument }

        // A request can regenerate derived data only. Never infer an approval
        // for another edit from a finding, filenames, model text or a retry.
        var seen = Set<String>()
        for _ in 0..<3 {
            guard let fix = review.automatic, seen.insert(fix + review.revision).inserted else { break }
            try await job.check(review.revision)
            let before = review.findings.filter { $0.repair != nil }.count
            let note: String?
            do { note = try await job.repair(fix, revision: review.revision, findings: review.findings) }
            catch is CancellationError { throw CancellationError() }
            catch {
                try await fence()
                var current = try await job.inspect()
                current.repairs = review.repairs
                current.findings.append(.init("repairFailed", .blocker, request.area.rawValue, nil,
                    "自动处理未完成，请打开工程检查。", "Automatic repair did not finish. Check the project."))
                review = current
                break
            }
            guard let note else { break }
            var next = try await job.inspect()
            next.repairs = review.repairs + [note]
            review = next
            if next.findings.filter({ $0.repair != nil }).count >= before { break }
        }
        guard case .deliver(let draft) = action, draft || !review.blocked else { return Result(review: review) }
        return try await job.package(review, draft: draft, operationKey: operationKey, inputRevision: expected)
    }

    @MainActor private struct Job {
        let request: StudioDeliveryRequest
        let record: PersonalContentRecord
        let directory: URL
        let fence: Fence
        var area: String { request.area.rawValue }

        func revision() async throws -> String {
            try Task.checkCancellation()
            try await fence()
            let input: String
            switch request.area {
            case .cad, .cam:
                input = try await StudioCADDelivery.fingerprint(record: record, directory: directory, area: area)
            case .pcb:
                input = try await StudioPCBDelivery.fingerprint(record: record, directory: directory)
            case .print:
                input = try await StudioPrintDelivery.fingerprint(record, directory)
            }
            return StudioToolOutput.hash(try StudioToolOutput.data(request) + Data(input.utf8))
        }

        func check(_ expected: String) async throws {
            guard try await revision() == expected else { throw PersonalContentError.changedDocument }
            try await fence()
            try Task.checkCancellation()
        }

        func inspect() async throws -> StudioDeliveryReview {
            let token = try await revision()
            let issues: [StudioDeliveryFinding]
            switch request.area {
            case .cad, .cam:
                issues = try await StudioCADDelivery.inspect(record: record, directory: directory, area: area)
            case .pcb:
                issues = try await StudioPCBDelivery.inspect(record: record, directory: directory,
                    boardID: request.boardID, variant: request.variant)
            case .print:
                issues = try await StudioPrintDelivery.inspect(record, directory)
            }
            try await check(token)
            return .init(request: request, revision: token, findings: issues)
        }

        func repair(_ fix: String, revision: String, findings: [StudioDeliveryFinding]) async throws -> String? {
            switch (request.area, fix) {
            case (.pcb, "restoreModel"):
                let count = try await StudioPCBDelivery.restoreModels(record: record, directory: directory)
                guard count > 0 else { return nil }
                return IDELanguageRunText.t("从工程恢复了 \(count) 个模型", "Restored \(count) embedded models")
            case (.print, "slice"):
                guard let session = try await StudioPrintDelivery.session(record, directory) else { return nil }
                try await check(revision)
                guard !session.cadSourceNeedsUpdate, !session.hasUnsavedSettings else { throw PersonalContentError.changedDocument }
                let plates = Set(findings.filter { $0.repair == "slice" }.compactMap(\.objectID))
                try await session.regenerateForDelivery(plates)
                try await PersonalContentService.shared.library().markChanged(record.id)
                return IDELanguageRunText.t("按原排版和参数重新切片", "Re-sliced with the saved layout and settings")
            case (.cam, "calculate"):
                let document = try await PersonalCADSessions.open(id: record.id, directory: directory)
                guard let model = try ManufacturingSessions.readExistingCAD(document: document,
                    directory: directory.appendingPathComponent("Manufacturing"), ownerID: record.id),
                    !model.isBusy, !model.requiresSourceUpdate else { return nil }
                try await ManufacturingSessions.validateCADSource(document: document, model: model, ownerID: record.id)
                try await check(revision)
                _ = try await model.calculateAndWait()
                try await PersonalContentService.shared.library().markChanged(record.id)
                return IDELanguageRunText.t("按原工序重新计算刀路", "Recalculated the saved operations")
            default: return nil
            }
        }

        func package(_ review: StudioDeliveryReview, draft: Bool, operationKey: String?, inputRevision: String?) async throws -> Result {
            typealias Batch = StudioDeliveryBatch
            let root = try Batch.root(record.id)
            let id = UUID(), manager = FileManager.default
            let stage = root.appendingPathComponent("." + id.uuidString, isDirectory: true)
            let files = stage.appendingPathComponent("files", isDirectory: true)
            let package = stage.appendingPathComponent("package", isDirectory: true)
            try manager.createDirectory(at: stage, withIntermediateDirectories: false)
            defer { try? manager.removeItem(at: stage) }
            for folder in [files, package] { try manager.createDirectory(at: folder, withIntermediateDirectories: false) }
            try await check(review.revision)
            let urls: [URL]
            switch request.area {
            case .cad, .cam:
                urls = try await StudioCADDelivery.export(record: record, directory: directory, area: area, destination: files, draft: draft)
            case .pcb:
                urls = try await StudioPCBDelivery.export(record: record, directory: directory, boardID: request.boardID,
                    variant: request.variant, destination: files, draft: draft)
            case .print:
                urls = try await StudioPrintDelivery.export(record, directory, files, draft: draft)
            }
            guard !urls.isEmpty else { return Result(review: review) }
            try await check(review.revision)
            let archive = try await StudioDeliveryPackage.build(files: urls, destination: package, title: record.title,
                projectID: record.id, revision: review.revision, draft: draft, findings: review.findings, repairs: review.repairs)
            try await StudioDeliveryPackage.verify(archive)
            let batch = try await personalPreviewOffMain {
                let entries: [(URL, Batch.Member.Kind)] = [(archive, .archive), (package.appendingPathComponent("Report.pdf"), .report)]
                    + urls.map { ($0, .file) }
                let members = try entries.map { url, kind -> Batch.Member in
                    let parent = kind == .file ? files : package
                    guard url.deletingLastPathComponent().standardizedFileURL.path == parent.standardizedFileURL.path else {
                        throw PersonalContentError.invalidProject
                    }
                    let source = try PersonalPreviewFile(root: stage, url: url, maximumBytes: 1_073_741_824)
                    return .init(kind: kind, name: url.lastPathComponent, bytes: Int(source.identity.size), sha256: try source.sha256())
                }
                let value = Batch(id: id, date: Date(), review: review, draft: draft, members: members,
                                  operationKey: operationKey, inputRevision: inputRevision)
                let data = try JSONEncoder().encode(value)
                guard data.count <= 8 * 1_024 * 1_024 else { throw PersonalFileActionError.tooLarge }
                try data.write(to: stage.appendingPathComponent("receipt.json"), options: .withoutOverwriting)
                return value
            }
            let final = try await inspect()
            guard final.revision == review.revision,
                  draft || (!final.blocked && Set(final.findings) == Set(review.findings)) else {
                throw PersonalContentError.changedDocument
            }
            try manager.moveItem(at: stage, to: root.appendingPathComponent(id.uuidString, isDirectory: true))
            return Result(review: review, batch: batch)
        }
    }
}
#endif
