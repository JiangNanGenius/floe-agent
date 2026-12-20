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
    static let description = "Use studio.review revision. Automatically repair eligible issues, recheck, then create a new verified ZIP, PDF and individual files. Blockers prevent final delivery. Use draft=true for clearly labeled readable drafts. Never overwrite a user file or send to a device."
}
enum DeliveryStatus: StudioDeliveryCommand {
    static let operation = StudioDeliveryOperation.status
    static let description = "Look up an existing delivery by projectID and batchID. Verify the ZIP and compare the source revision. Do not repeat a successful delivery."
}

nonisolated struct StudioDeliveryArguments: Decodable, Sendable {
    let projectID: UUID
    var area: StudioDeliveryArea?
    var boardID: UUID?
    var variant: String?
    var expectedRevision: String?
    var draft: Bool?
    var batchID: UUID?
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
            return #"{"type":"object","properties":{"projectID":{"type":"string","format":"uuid"},"batchID":{"type":"string","format":"uuid"}},"required":["projectID","batchID"],"additionalProperties":false}"#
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
        guard (args.batchID != nil) == (op == .status), (args.area == nil) == (op == .status),
              op == .deliver || args.draft == nil, args.area == .pcb || (args.boardID == nil && args.variant == nil),
              (args.variant?.utf8.count ?? 0) <= 128,
              op.writes ? args.expectedRevision?.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil : args.expectedRevision == nil
        else { throw PersonalContentError.invalidProject }
    }

    func execute(_ args: Arguments, context: ToolContext) async throws -> ToolExecutionOutput {
        try validate(args)
        return try await coordinator.deliveryTool(Command.operation, args, context: context)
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
            guard let batch = args.batchID else { throw PersonalContentError.invalidProject }
            prior = try await personalPreviewOffMain { try StudioDeliveryBatch.load(id, id: batch) }
            action = .review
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
        if let batch, let zip = batch.members.first(where: { $0.kind == .archive }) {
            let file = try await personalPreviewOffMain { try batch.verified(zip) }
            if operation == .status {
                try await StudioDeliveryPackage.verify(file)
            } else if zip.bytes <= RunOutputCaps.standard.perFileBytes {
                publication = try await StudioResultPublication.publish(file: file, projectRoot: file.deletingLastPathComponent(),
                    action: "deliver", context: context, validateSource: fence)
            }
        }
        try await fence()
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
            let sourceChanged: Bool?
            let fileCount: Int?
            let zipAttached: Bool
            let delivery: StudioDelivery.Outcome?
        }
        let delivery = operation.writes ? await environment?.studioDelivery.flush(id) : nil
        var output = try StudioToolOutput.make(Summary(projectID: id, area: area, revision: review.revision, blocked: review.blocked,
            findings: Array(review.findings.prefix(12)), totalFindings: review.findings.count, repairs: review.repairs,
            batchID: batch?.id, draft: batch?.draft, sourceChanged: batch.map { $0.review.revision != review.revision },
            fileCount: batch?.members.count, zipAttached: publication != nil, delivery: delivery))
        if let publication { output.outputFiles = [publication.file] }
        return output
    }
}
#endif
