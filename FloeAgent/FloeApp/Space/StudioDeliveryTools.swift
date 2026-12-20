// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import FloeCore
import FloeModels
import FloeTools

enum StudioDeliveryOperation: String, Sendable {
    case review = "studio.review", repair = "studio.repair", deliver = "studio.deliver", status = "studio.deliveryStatus"
    var writes: Bool { self == .repair || self == .deliver }
}
protocol StudioDeliveryCommand: Sendable {
    static var operation: StudioDeliveryOperation { get }
    static var description: String { get }
}
enum ReviewDelivery: StudioDeliveryCommand {
    static let operation = StudioDeliveryOperation.review
    static let description = "Inspect a bound CAD, CAM, print or PCB project before delivery. Returns a scoped revision, blockers, object IDs and available repairs. Keep the exact area, boardID and variant for subsequent calls."
}
enum RepairDelivery: StudioDeliveryCommand {
    static let operation = StudioDeliveryOperation.repair
    static let description = "Rebuild missing derived results or restore matching embedded models, then inspect again. Requires the exact studio.review revision. Never changes geometry, settings, components or sends to a device."
}
enum ExportDelivery: StudioDeliveryCommand {
    static let operation = StudioDeliveryOperation.deliver
    static let description = "Use studio.review revision. Automatically repair eligible issues, recheck, then create a verified ZIP, PDF, individual files and a restorable project snapshot in persistent storage. Blockers prevent final delivery. Use draft=true for clearly labeled readable drafts. Never overwrite a user file or send to a device."
}
enum DeliveryStatus: StudioDeliveryCommand {
    static let operation = StudioDeliveryOperation.status
    static let description = "Look up an existing delivery by projectID and batchID: re-verify the ZIP, report, files and restorable snapshot, compare the source revision and attach the verified same-version ZIP. Pass fileName (an exact member name such as Report.pdf or a single exported file) to attach just that verified member instead. Omit batchID (optionally with area) to list recent delivery versions and whether each has a restorable snapshot. Do not repeat a successful delivery."
}

nonisolated struct StudioDeliveryArguments: Decodable, Sendable {
    let projectID: UUID
    var area: StudioDeliveryArea?
    var boardID: UUID?
    var variant: String?
    var expectedRevision: String?
    var draft: Bool?
    var batchID: UUID?
    var fileName: String?
}

struct StudioDeliveryTool<Command: StudioDeliveryCommand>: AgentTool {
    typealias Arguments = StudioDeliveryArguments
    static var name: String { Command.operation.rawValue }
    static var toolDescription: String { Command.description }
    static var isSideEffecting: Bool { Command.operation.writes }
    static var toolEffect: ToolEffect { isSideEffecting ? .internalState : .readOnly }
    static var riskLabels: Set<RiskLabel> { isSideEffecting ? [.persistsPersonalData] : [] }
    static var parametersJSON: String {
        if Command.operation == .status {
            return #"{"type":"object","properties":{"projectID":{"type":"string","format":"uuid"},"batchID":{"type":"string","format":"uuid"},"area":{"type":"string","enum":["cad","cam","print","pcb"]},"fileName":{"type":"string","maxLength":240}},"required":["projectID"],"additionalProperties":false}"#
        }
        var fields = #""projectID":{"type":"string","format":"uuid"},"area":{"type":"string","enum":["cad","cam","print","pcb"]},"boardID":{"type":"string","format":"uuid"},"variant":{"type":"string","maxLength":128}"#
        if isSideEffecting { fields += #","expectedRevision":{"type":"string","pattern":"^[0-9a-f]{64}$"}"# }
        if Command.operation == .deliver { fields += #","draft":{"type":"boolean"}"# }
        let required = isSideEffecting ? #"["projectID","area","expectedRevision"]"# : #"["projectID","area"]"#
        return #"{"type":"object","properties":{\#(fields)},"required":\#(required),"additionalProperties":false}"#
    }

    let coordinator: StudioCoordinator
    func validate(_ args: Arguments) throws {
        let op = Command.operation
        guard (args.variant?.utf8.count ?? 0) <= 128 else { throw PersonalContentError.invalidProject }
        if op == .status {
            guard args.boardID == nil, args.variant == nil, args.expectedRevision == nil, args.draft == nil else {
                throw PersonalContentError.invalidProject
            }
            if let name = args.fileName {
                guard args.batchID != nil, Self.isSafeMemberName(name) else { throw PersonalContentError.invalidProject }
            }
            return
        }
        guard args.batchID == nil, args.fileName == nil, args.area != nil,
              op == .deliver || args.draft == nil,
              args.area == .pcb || (args.boardID == nil && args.variant == nil),
              op.writes ? args.expectedRevision?.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil : args.expectedRevision == nil
        else { throw PersonalContentError.invalidProject }
    }

    func execute(_ args: Arguments, context: ToolContext) async throws -> ToolExecutionOutput {
        try validate(args)
        return try await coordinator.deliveryTool(Command.operation, args, context: context)
    }

    static func isSafeMemberName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 240 && !name.contains(":") && !name.contains("/") && !name.contains("\\")
            && RunOutputFile.isValidDisplayName(name)
    }
}

extension StudioCoordinator {
    func deliveryTool(_ operation: StudioDeliveryOperation, _ args: StudioDeliveryArguments,
                      context: ToolContext) async throws -> ToolExecutionOutput {
        let id = args.projectID
        let value = try await location(id, context: context, editing: operation.writes, allowedNames: [operation.rawValue])
        if operation.writes {
            try requireMutationGrant(context)
            guard mutating.insert(id).inserted else { throw PersonalContentError.changedDocument }
        }
        defer { if operation.writes { mutating.remove(id) } }
        let fence: StudioDeliveryCenter.Fence = { [self] in
            try context.cancellation.throwIfCancelled()
            let now = try await location(id, context: context, editing: operation.writes, allowedNames: [operation.rawValue])
            guard now.url == value.url, now.record.kind == value.record.kind, now.record.title == value.record.title else {
                throw PersonalContentError.changedDocument
            }
        }
        let action: StudioDeliveryCenter.Action
        let prior: StudioDeliveryBatch?
        switch operation {
        case .review: action = .review; prior = nil
        case .repair: action = .repair; prior = nil
        case .deliver: action = .deliver(draft: args.draft ?? false); prior = nil
        case .status:
            if let batchID = args.batchID {
                let loaded = try await personalPreviewOffMain { try StudioDeliveryBatch.load(id, id: batchID) }
                try await loaded.verifyAll()
                prior = loaded
                action = .review
            } else {
                return try await deliveryHistory(id: id, record: value.record, directory: value.url,
                                                 area: args.area, context: context, fence: fence)
            }
        }
        guard let area = prior?.review.request.area ?? args.area else { throw PersonalContentError.invalidProject }
        let request = prior?.review.request ?? StudioDeliveryRequest(projectID: id, area: area, boardID: args.boardID, variant: args.variant)
        let key = context.toolCallID.flatMap { call in
            call.isEmpty ? nil : StudioToolOutput.hash(Data((context.runID.uuidString + "/" + call).utf8))
        }
        if operation.writes && key == nil { throw PersonalContentError.invalidProject }
        let work = Task {
            try await StudioDeliveryCenter.shared.perform(action, request: request, expected: args.expectedRevision,
                record: value.record, directory: value.url, operationKey: key, fence: fence)
        }
        let monitor = Task {
            while !Task.isCancelled {
                if context.cancellation.isCancelled { work.cancel(); return }
                try? await Task.sleep(for: .milliseconds(150))
            }
        }
        defer { monitor.cancel() }
        let result = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
        let review = result.review
        let batch = prior ?? result.batch
        if !review.repairs.isEmpty { changed(id) }
        var publication: StudioPublishedResult?
        var publishedName: String?
        if let batch {
            if operation == .status {
                try await batch.verifyAll()
                let member: StudioDeliveryBatch.Member?
                if let fileName = args.fileName {
                    member = batch.members.first(where: { $0.name == fileName })
                    guard member != nil else { throw PersonalContentError.invalidProject }
                } else {
                    member = batch.members.first(where: { $0.kind == .archive })
                }
                if let member, member.bytes <= RunOutputCaps.standard.perFileBytes {
                    let file = try await personalPreviewOffMain { try batch.verified(member) }
                    publication = try await StudioResultPublication.publish(
                        file: file, projectRoot: file.deletingLastPathComponent(),
                        action: "status", fileKey: member.name, context: context, validateSource: fence)
                    publishedName = member.name
                }
            } else if let zip = batch.members.first(where: { $0.kind == .archive }),
                      zip.bytes <= RunOutputCaps.standard.perFileBytes {
                let file = try await personalPreviewOffMain { try batch.verified(zip) }
                publication = try await StudioResultPublication.publish(file: file, projectRoot: file.deletingLastPathComponent(),
                    action: "deliver", fileKey: zip.name, context: context, validateSource: fence)
                publishedName = zip.name
            }
        }
        try await fence()
        struct MemberEntry: Encodable {
            let name: String
            let kind: StudioDeliveryBatch.Member.Kind
            let bytes: Int
            let sha256: String
        }
        struct Summary: Encodable {
            let projectID: UUID
            let area: StudioDeliveryArea
            let revision: String
            let blocked: Bool
            let findings: [StudioDeliveryFinding]
            let totalFindings: Int
            let repairs: [String]
            let batchID: UUID?
            let draft: Bool?
            let pinned: Bool?
            let reused: Bool?
            let sourceChanged: Bool?
            let fileCount: Int?
            let hasSnapshot: Bool?
            let snapshotIncludesUnsaved: Bool?
            let snapshotIssue: String?
            let zipAttached: Bool
            let publishedFile: String?
            let members: [MemberEntry]?
            let delivery: StudioDelivery.Outcome?
        }
        let delivery = operation.writes ? await environment?.studioDelivery.flush(id) : nil
        var output = try StudioToolOutput.make(Summary(projectID: id, area: area, revision: review.revision, blocked: review.blocked,
            findings: Array(review.findings.prefix(12)), totalFindings: review.findings.count, repairs: review.repairs,
            batchID: batch?.id, draft: batch?.draft, pinned: batch?.pinned,
            reused: operation == .deliver ? result.reused : nil,
            sourceChanged: batch.map { $0.review.revision != review.revision },
            fileCount: batch?.members.count, hasSnapshot: batch.map { $0.snapshot != nil },
            snapshotIncludesUnsaved: batch?.snapshot?.includesUnsaved, snapshotIssue: batch?.snapshotIssue,
            zipAttached: publication != nil, publishedFile: publishedName,
            members: batch.map { $0.members.map { MemberEntry(name: $0.name, kind: $0.kind, bytes: $0.bytes, sha256: $0.sha256) } },
            delivery: delivery))
        if let publication { output.outputFiles = [publication.file] }
        return output
    }

    private func deliveryHistory(id: UUID, record: PersonalContentRecord, directory: URL,
                                 area: StudioDeliveryArea?, context: ToolContext,
                                 fence: @escaping StudioDeliveryCenter.Fence) async throws -> ToolExecutionOutput {
        let choices = StudioDeliveryArea.choices(record.kind)
        let selected = area.flatMap { choices.contains($0) ? $0 : nil } ?? choices.first
        guard let selected else { throw PersonalContentError.invalidProject }
        let saved = try await personalPreviewOffMain { try StudioDeliveryBatch.history(id, area: selected) }
        let current = try await StudioDeliveryCenter.shared.perform(
            .review, request: StudioDeliveryRequest(projectID: id, area: selected),
            expected: nil, record: record, directory: directory, fence: fence)
        try await fence()
        struct VersionEntry: Encodable {
            let batchID: UUID
            let date: Date
            let draft: Bool
            let pinned: Bool
            let revision: String
            let blocked: Bool
            let findings: Int
            let fileCount: Int
            let hasArchive: Bool
            let hasSnapshot: Bool
            let snapshotIssue: String?
            let matchesCurrentRevision: Bool
        }
        struct HistorySummary: Encodable {
            let projectID: UUID
            let area: StudioDeliveryArea
            let currentRevision: String
            let totalVersions: Int
            let versions: [VersionEntry]
        }
        let entries = saved.prefix(12).map { batch in
            VersionEntry(batchID: batch.id, date: batch.date, draft: batch.draft, pinned: batch.pinned,
                         revision: batch.review.revision, blocked: batch.review.blocked,
                         findings: batch.review.findings.count, fileCount: batch.members.count,
                         hasArchive: batch.members.contains(where: { $0.kind == .archive }),
                         hasSnapshot: batch.snapshot != nil, snapshotIssue: batch.snapshotIssue,
                         matchesCurrentRevision: batch.review.revision == current.review.revision)
        }
        return try StudioToolOutput.make(HistorySummary(projectID: id, area: selected,
            currentRevision: current.review.revision, totalVersions: saved.count, versions: Array(entries)))
    }
}

// MARK: - Restricted independent copies and parallel merge

/// Keep the derived delivery decision in tool replies without persisting a
/// second source of truth in signed manifests or old snapshots.
private nonisolated struct StudioCopyReviewReceipt: Encodable {
    let request: StudioDeliveryRequest
    let revision: String
    let findings: [StudioDeliveryFinding]
    let repairs: [String]
    let blocked: Bool

    init(_ review: StudioDeliveryReview) {
        request = review.request
        revision = review.revision
        findings = review.findings
        repairs = review.repairs
        blocked = review.blocked
    }
}

nonisolated struct StudioCopyArguments: Decodable, Sendable {
    let projectID: UUID
    let action: String
    var area: StudioDeliveryArea?
    var boardID: UUID?
    var variant: String?
    var expectedRevision: String?
    var title: String?
    var batchID: UUID?
}

struct StudioCopyTool: AgentTool {
    typealias Arguments = StudioCopyArguments
    static let name = "studio.copy"
    static let toolDescription = "Create or update a restricted independent Space copy of an authorized CAD, CAM, print or PCB work without changing the original. action=create: pass expectedRevision from studio.review (or batchID of a verified kept/delivered snapshot) and optional title; returns the new copy's projectID, openURL and shared CAD baseVersionID. Edit parameters/geometry in the copy with studio.edit using the copy's projectID. action=sync: inside an independent copy ONLY, pass the copy's projectID, area (cam, print or pcb) and its exact studio.review expectedRevision to sync changed CAD geometry into the copy's CAM setup or print plates, recalculate/re-slice (or restore embedded PCB models), and recheck. Never runs on an original, never expands original permissions, never connects to a machine, starts a print or sends externally."
    static let isSideEffecting = true
    static let toolEffect: ToolEffect = .internalState
    static let riskLabels: Set<RiskLabel> = [.persistsPersonalData]
    static let parametersJSON = #"{"type":"object","properties":{"projectID":{"type":"string","format":"uuid"},"action":{"type":"string","enum":["create","sync"]},"area":{"type":"string","enum":["cad","cam","print","pcb"]},"boardID":{"type":"string","format":"uuid"},"variant":{"type":"string","maxLength":128},"expectedRevision":{"type":"string","pattern":"^[0-9a-f]{64}$"},"title":{"type":"string","minLength":1,"maxLength":160},"batchID":{"type":"string","format":"uuid"}},"required":["projectID","action"],"additionalProperties":false}"#

    let coordinator: StudioCoordinator

    func validate(_ args: Arguments) throws {
        guard args.action == "create" || args.action == "sync" else { throw PersonalContentError.invalidProject }
        if let title = args.title { _ = try StudioCopyLineage.validatedTitle(title) }
        if let variant = args.variant, variant.utf8.count > 128 { throw PersonalContentError.invalidProject }
        if args.area != .pcb, args.boardID != nil || args.variant != nil { throw PersonalContentError.invalidProject }
        if let revision = args.expectedRevision {
            guard revision.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil else {
                throw PersonalContentError.invalidProject
            }
        }
        switch args.action {
        case "create":
            guard (args.batchID == nil) != (args.expectedRevision == nil) else { throw PersonalContentError.invalidProject }
        case "sync":
            guard let area = args.area, area != .cad, args.batchID == nil, args.title == nil,
                  args.expectedRevision != nil else { throw PersonalContentError.invalidProject }
        default:
            throw PersonalContentError.invalidProject
        }
    }

    func execute(_ args: Arguments, context: ToolContext) async throws -> ToolExecutionOutput {
        try validate(args)
        return try await coordinator.copyTool(args, context: context)
    }
}

nonisolated struct StudioMergeArguments: Decodable, Sendable {
    let projectID: UUID
    let incomingProjectID: UUID
    var baseVersionID: UUID?
    var area: StudioDeliveryArea?
    var title: String?
    var expectedRevision: String?
    var incomingRevision: String?
    var resolutions: [String: String]?
    var syncDerived: Bool?
}

struct StudioMergeTool: AgentTool {
    typealias Arguments = StudioMergeArguments
    static let name = "studio.merge"
    static let toolDescription = "Read both copies with studio.review area=cad and supply the two revision tokens. Compare two authorized 3D CAD copies against their verified common baseline (baseVersionID, or the copies' recorded shared baseline) and merge compatible feature/parameter changes into a BRAND-NEW independent copy. Both source copies and the original are preserved untouched. If real conflicts exist and resolutions is omitted, returns status=conflicts with exact feature rows (current vs incoming) and creates nothing; ask the user, then call again with resolutions mapping each conflict row ID to \"current\" or \"incoming\". Unsupported edits (sketch/variable/appearance changes) are refused explicitly. Optional area=cam|print with syncDerived=true (default) also syncs and regenerates derived results inside the new merged copy. Never controls a machine or starts a print."
    static let isSideEffecting = true
    static let toolEffect: ToolEffect = .internalState
    static let riskLabels: Set<RiskLabel> = [.persistsPersonalData]
    static let parametersJSON = #"{"type":"object","properties":{"projectID":{"type":"string","format":"uuid"},"incomingProjectID":{"type":"string","format":"uuid"},"baseVersionID":{"type":"string","format":"uuid"},"area":{"type":"string","enum":["cad","cam","print"]},"title":{"type":"string","minLength":1,"maxLength":160},"expectedRevision":{"type":"string","pattern":"^[0-9a-f]{64}$"},"incomingRevision":{"type":"string","pattern":"^[0-9a-f]{64}$"},"resolutions":{"type":"object","additionalProperties":{"type":"string","enum":["current","incoming"]}},"syncDerived":{"type":"boolean"}},"required":["projectID","incomingProjectID","expectedRevision","incomingRevision"],"additionalProperties":false}"#

    let coordinator: StudioCoordinator

    func validate(_ args: Arguments) throws {
        guard args.projectID != args.incomingProjectID, args.area != .pcb,
              args.expectedRevision != nil, args.incomingRevision != nil else { throw PersonalContentError.invalidProject }
        if let title = args.title { _ = try StudioCopyLineage.validatedTitle(title) }
        for revision in [args.expectedRevision, args.incomingRevision].compactMap({ $0 }) {
            guard revision.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil else {
                throw PersonalContentError.invalidProject
            }
        }
        if let resolutions = args.resolutions {
            guard resolutions.count <= StudioCopyMergePlanner.maximumResolutions,
                  resolutions.values.allSatisfy({ $0 == "current" || $0 == "incoming" }) else {
                throw StudioCopyError.invalidResolutions("invalidChoice")
            }
        }
    }

    func execute(_ args: Arguments, context: ToolContext) async throws -> ToolExecutionOutput {
        try validate(args)
        return try await coordinator.mergeTool(args, context: context)
    }
}

extension StudioCoordinator {
    func copyTool(_ args: StudioCopyArguments, context: ToolContext) async throws -> ToolExecutionOutput {
        let id = args.projectID
        let allowed: Set<String> = [StudioCopyTool.name]
        let conversationID = try await conversation(context, allowedNames: allowed)
        let value = try await location(id, context: context, editing: true, allowedNames: allowed)
        try requireMutationGrant(context)
        guard mutating.insert(id).inserted else { throw PersonalContentError.changedDocument }
        defer { mutating.remove(id) }
        let use = try PersonalLibraryFileActions.acquireUse(id: id, directory: value.url)
        defer { use.release() }
        guard let call = context.toolCallID, !call.isEmpty else {
            throw FloeError.validationFailed("Missing approved call identity")
        }
        let key = "\(context.runID)/\(call)"
        let digest = StudioToolOutput.hash(try StudioToolOutput.data([
            id.uuidString, args.action, args.area?.rawValue ?? "", args.boardID?.uuidString ?? "",
            args.variant ?? "", args.expectedRevision ?? "", args.title ?? "", args.batchID?.uuidString ?? "",
        ]))
        let authority = try access.get()
        let fence: StudioDeliveryCenter.Fence = { [self] in
            try context.cancellation.throwIfCancelled()
            let now = try await location(id, context: context, editing: true, allowedNames: allowed)
            guard now.url == value.url, now.record.kind == value.record.kind,
                  now.record.title == value.record.title else { throw PersonalContentError.changedDocument }
        }
        struct CopyReceipt: Encodable {
            let action: String
            let projectID: UUID
            let sourceProjectID: UUID
            let record: PersonalContentRecord
            let openURL: String
            let lineage: StudioCopyLineage
            let baseVersionName: String?
            let review: StudioCopyReviewReceipt?
            let notes: [String]
            let replayed: Bool
            let delivery: StudioDelivery.Outcome?
        }
        if args.action == "create" {
            let reservedID = try await authority.reserveCreation(operationKey: key, digest: digest)
            if let existing = try? await PersonalContentService.shared.library().resolve(reservedID),
               let existingLineage = StudioProjectCopyService.loadLineage(in: existing.url), existingLineage.copyProjectID == reservedID {
                try await authority.finishCreation(conversationID: conversationID, projectID: reservedID)
                return try StudioToolOutput.make(CopyReceipt(
                    action: "create", projectID: reservedID, sourceProjectID: id, record: existing.record,
                    openURL: "floe://work/" + reservedID.uuidString.lowercased(),
                    lineage: existingLineage,
                    baseVersionName: nil, review: nil, notes: [], replayed: true, delivery: nil))
            }
            let batch: StudioDeliveryBatch?
            if let batchID = args.batchID {
                batch = try await personalPreviewOffMain { try StudioDeliveryBatch.load(id, id: batchID) }
            } else { batch = nil }
            let outcome = try await StudioProjectCopyService.createCopy(
                from: value.record, directory: value.url, title: args.title, area: args.area,
                boardID: args.boardID, variant: args.variant,
                batch: batch, expectedRevision: args.expectedRevision, id: reservedID, fence: fence)
            try await authority.finishCreation(conversationID: conversationID, projectID: outcome.record.id)
            changed(outcome.record.id)
            let copyDirectory = try await PersonalContentService.shared.library().resolve(outcome.record.id).url
            let review = try? await StudioDeliveryCenter.shared.perform(
                .review, request: StudioDeliveryRequest(projectID: outcome.record.id,
                    area: args.area ?? StudioDeliveryArea.choices(outcome.record.kind).first ?? .cad,
                    boardID: args.boardID, variant: args.variant),
                expected: nil, record: outcome.record, directory: copyDirectory,
                fence: fence).review
            return try StudioToolOutput.make(CopyReceipt(
                action: "create", projectID: outcome.record.id, sourceProjectID: id, record: outcome.record,
                openURL: "floe://work/" + outcome.record.id.uuidString.lowercased(),
                lineage: outcome.lineage, baseVersionName: outcome.baseVersionName,
                review: review.map(StudioCopyReviewReceipt.init), notes: [], replayed: false, delivery: nil))
        }
        guard let area = args.area else { throw PersonalContentError.invalidProject }
        let copyLineage = try StudioProjectCopyService.requireIndependentCopy(value.record, directory: value.url)
        if let committed = try await authority.committedEdit(key, projectID: id, digest: digest) {
            let reviewed = try await StudioDeliveryCenter.shared.perform(
                .review, request: StudioDeliveryRequest(projectID: id, area: area, boardID: args.boardID, variant: args.variant),
                expected: nil, record: value.record, directory: value.url, fence: fence)
            return try StudioToolOutput.make(CopyReceipt(
                action: "sync", projectID: id, sourceProjectID: id, record: value.record,
                openURL: "floe://work/" + id.uuidString.lowercased(),
                lineage: copyLineage,
                baseVersionName: nil, review: StudioCopyReviewReceipt(reviewed.review), notes: committed.isEmpty ? [] : [committed],
                replayed: true, delivery: nil))
        }
        let outcome = try await StudioProjectCopyService.synchronizeCopy(
            record: value.record, directory: value.url, area: area, boardID: args.boardID,
            variant: args.variant, expectedRevision: args.expectedRevision, fence: fence)
        changed(id)
        let sync = await environment?.studioDelivery.flush(id)
        try await authority.recordEdit(key, projectID: id, digest: digest, revision: outcome.review.revision)
        return try StudioToolOutput.make(CopyReceipt(
            action: "sync", projectID: id, sourceProjectID: id, record: value.record,
            openURL: "floe://work/" + id.uuidString.lowercased(),
            lineage: copyLineage,
            baseVersionName: nil, review: StudioCopyReviewReceipt(outcome.review), notes: outcome.notes,
            replayed: false, delivery: sync))
    }

    func mergeTool(_ args: StudioMergeArguments, context: ToolContext) async throws -> ToolExecutionOutput {
        let allowed: Set<String> = [StudioMergeTool.name]
        let conversationID = try await conversation(context, allowedNames: allowed)
        let current = try await location(args.projectID, context: context, editing: true, allowedNames: allowed)
        let incoming = try await location(args.incomingProjectID, context: context, editing: false, allowedNames: allowed)
        try requireMutationGrant(context)
        guard mutating.insert(args.projectID).inserted else { throw PersonalContentError.changedDocument }
        defer { mutating.remove(args.projectID) }
        guard let call = context.toolCallID, !call.isEmpty else {
            throw FloeError.validationFailed("Missing approved call identity")
        }
        guard let currentToken = args.expectedRevision, let incomingToken = args.incomingRevision else {
            throw StudioCopyError.staleRevision
        }
        let area = args.area ?? .cad
        let key = "\(context.runID)/\(call)"
        let orderedResolutions = (args.resolutions ?? [:]).sorted { $0.key < $1.key }.map { [$0.key, $0.value] }
        let digest = StudioToolOutput.hash(try StudioToolOutput.data([
            args.projectID.uuidString, args.incomingProjectID.uuidString, args.baseVersionID?.uuidString ?? "",
            area.rawValue, args.title ?? "", args.expectedRevision ?? "", args.incomingRevision ?? "",
            StudioToolOutput.hash(try StudioToolOutput.data(orderedResolutions)),
            String(args.syncDerived ?? true),
        ]))
        let authority = try access.get()
        let fence: StudioDeliveryCenter.Fence = { [self] in
            try context.cancellation.throwIfCancelled()
            let a = try await location(args.projectID, context: context, editing: true, allowedNames: allowed)
            let b = try await location(args.incomingProjectID, context: context, editing: false, allowedNames: allowed)
            guard a.url == current.url, b.url == incoming.url else { throw PersonalContentError.changedDocument }
        }
        let reservedID = try await authority.reserveCreation(operationKey: key, digest: digest)
        if let existing = try? await PersonalContentService.shared.library().resolve(reservedID),
           let lineage = StudioProjectCopyService.loadLineage(in: existing.url), lineage.copyProjectID == reservedID {
            // Creation precedes applying the merge. A copy alone is not a commit receipt.
            guard let committed = try await authority.committedEdit(key, projectID: reservedID, digest: digest) else {
                throw StudioCopyError.sourceChanged
            }
            try await fence()
            let directory = try await PersonalContentService.shared.library().resolve(reservedID).url
            let reviewed = try await StudioDeliveryCenter.shared.perform(
                .review, request: StudioDeliveryRequest(projectID: reservedID, area: area),
                expected: nil, record: existing.record, directory: directory, fence: fence)
            guard reviewed.review.revision == committed else { throw StudioCopyError.staleRevision }
            try await authority.finishCreation(conversationID: conversationID, projectID: reservedID)
            struct ReplayReceipt: Encodable {
                let status = "merged"
                let record: PersonalContentRecord
                let openURL: String
                let lineage: StudioCopyLineage
                let review: StudioCopyReviewReceipt
                let replayed = true
            }
            return try StudioToolOutput.make(ReplayReceipt(
                record: existing.record, openURL: "floe://work/" + reservedID.uuidString.lowercased(),
                lineage: lineage, review: StudioCopyReviewReceipt(reviewed.review)))
        }
        let outcome = try await StudioProjectCopyService.mergeCopies(
            current: current, incoming: incoming, baseVersionID: args.baseVersionID,
            title: args.title, area: area, expectedCurrentRevision: args.expectedRevision,
            expectedIncomingRevision: args.incomingRevision, resolutions: args.resolutions,
            syncDerived: args.syncDerived ?? true, id: reservedID, fence: fence)
        switch outcome {
        case .conflicts(let preflight):
            struct ConflictReceipt: Encodable {
                let status = "conflicts"
                let baseVersionID: UUID
                let baseContentSHA256: String
                let currentRevision: String
                let incomingRevision: String
                let conflictIDs: [String]
                let totalRows: Int
                let totalConflicts: Int
                let conflicts: [StudioCopyMergePlanner.Row]
                let nextAction: String
            }
            return try StudioToolOutput.make(ConflictReceipt(
                baseVersionID: preflight.baseVersionID, baseContentSHA256: preflight.baseContentSHA256,
                currentRevision: currentToken,
                incomingRevision: incomingToken,
                conflictIDs: preflight.review.conflictIDs, totalRows: preflight.rows.count,
                totalConflicts: preflight.conflicts.count,
                conflicts: Array(preflight.conflicts.prefix(40)),
                nextAction: "No copy was created. Ask the user to choose current or incoming for each conflict ID, then call studio.merge again with resolutions."))
        case .merged(let record, let lineage, let preflight, let applied, let notes, let review, _):
            try await fence()
            try await authority.recordEdit(key, projectID: record.id, digest: digest, revision: review.revision)
            try await authority.finishCreation(conversationID: conversationID, projectID: record.id)
            changed(record.id)
            let sync = await environment?.studioDelivery.flush(record.id)
            struct MergeReceipt: Encodable {
                let status = "merged"
                let record: PersonalContentRecord
                let openURL: String
                let lineage: StudioCopyLineage
                let baseVersionID: UUID
                let applied: Bool
                let totalRows: Int
                let resolvedConflicts: Int
                let rows: [StudioCopyMergePlanner.Row]
                let syncNotes: [String]
                let review: StudioCopyReviewReceipt
                let delivery: StudioDelivery.Outcome?
                let replayed = false
            }
            return try StudioToolOutput.make(MergeReceipt(
                record: record, openURL: "floe://work/" + record.id.uuidString.lowercased(),
                lineage: lineage, baseVersionID: preflight.baseVersionID, applied: applied,
                totalRows: preflight.rows.count, resolvedConflicts: preflight.conflicts.count,
                rows: Array(preflight.rows.prefix(40)), syncNotes: notes, review: StudioCopyReviewReceipt(review), delivery: sync))
        }
    }
}
#endif
