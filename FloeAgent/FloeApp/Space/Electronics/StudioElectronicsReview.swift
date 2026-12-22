// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import FloeCore
import FloeModels
import FloeTools
import FloeElectronicsCore
import FloeElectronicsUI

/// Assistant contract for production/BOM review, portable 3D asset
/// inspection/repair and atomic batch replacement. Exposed through
/// `StudioElectronicsLibraryContract.actions` so the existing studio.run
/// validator/dispatcher owns admission without any host path input.
nonisolated enum StudioElectronicsReviewContract {
    static let actions = [
        "eda.inspect", "eda.production.review", "eda.assets.inspect", "eda.assets.repair",
        "eda.library.previewBatchReplace", "eda.library.batchReplace"
    ]
    static let formats: [String: String] = [
        "eda.inspect": "{expectedRevision:string,boardID?:UUID,variant?:string}. For a paged schematic index send only {expectedRevision,sheetOffset:0}; for a sheet send {expectedRevision,sheetID,signalOffset?:0} to list local/global labels and parent-child pins with positions and paired status. Follow nextOffset until absent. Other requests use combined inspection: live schematic/PCB/3D selection with component references, cross-probe targets, grouped BOM, production blockers/warnings and offline 3D asset readiness.",
        "eda.production.review": "{expectedRevision:string,boardID?:UUID,variant?:string}. Read-only BOM and production-package preflight. Dry-runs actual gerber/excellon/gerberTechnical/positions/bom exporters, supported DRC, schematic-PCB sync and offline model checks. Returns blockers, warnings, grouped BOM lines and per-format readiness.",
        "eda.assets.inspect": "{expectedRevision:string}. Read-only verification of every referenced 3D model against embedded envelope payloads and the App-owned verified cache, reporting SHA-256/Git blob, byte count, license attribution and missing/unverified issues.",
        "eda.assets.repair": "{expectedRevision:string,modelID?:string}. Repairs missing/corrupt local 3D model cache from verified embedded bytes first, otherwise re-downloads only the exact pinned Git object via the verified catalogue. Does not modify project geometry.",
        "eda.library.previewBatchReplace": "{expectedRevision:string,reference:libraryReference,componentIDs?:[UUID] (1...500 distinct) OR filter?:{value?:string,partNumber?:string,referencePrefix?:string,footprintID?:UUID,unassignedFootprintOnly?:boolean}}. Read-only per-component batch plan with canApply, requiredDifferenceCodes, blockingReasons, previewSourceSHA256 and previewSnapshotSHA256.",
        "eda.library.batchReplace": "{expectedRevision:string,reference:libraryReference,componentIDs?:[UUID],filter?:same filter,previewSourceSHA256:string,previewSnapshotSHA256:string,acceptedDifferences:[exact codes]}. Re-previews the exact selection and commits every component replacement in ONE atomic revision/CAS save and one undo entry; any blocked item or stale source refuses the whole batch."
    ]
}

/// Bounded projection of the saved revision. No PCB manufacture export or
/// network fetch is needed to answer a question about a schematic page.
nonisolated struct StudioSheetInspection: Encodable, Sendable {
    struct Page: Encodable, Sendable {
        let sheetID: UUID
        let number: Int
        let name: String
        let parentSheetID: UUID?
        let symbols: Int
        let wires: Int
        let signals: Int
    }
    struct Signal: Encodable, Sendable {
        let id: UUID
        let name: String
        let scope: String
        let position: EDAPoint
        let relatedSheetID: UUID?
        let paired: Bool?
    }
    let sheets: [Page]
    let signals: [Signal]
    let nextOffset: Int?

    static func page(in project: EDAProject, id: UUID?, offset: Int) throws -> Self {
        let pages = project.sheets
        var parents: [UUID: (UUID, EDASheetLink)] = [:]
        for parent in pages {
            for link in parent.children { parents[link.childSheetID] = (parent.id, link) }
        }
        func item(_ index: Int) -> Page {
            let sheet = pages[index]
            return Page(sheetID: sheet.id, number: index + 1, name: sheet.name, parentSheetID: parents[sheet.id]?.0,
                        symbols: sheet.symbols.count, wires: sheet.wires.count,
                        signals: sheet.labels.count + sheet.children.reduce(0) { $0 + $1.ports.count })
        }
        guard offset >= 0 else { throw FloeError.validationFailed("Negative schematic offset") }
        guard let id else {
            guard offset <= pages.count else { throw FloeError.validationFailed("Sheet offset out of range") }
            let end = min(pages.count, offset + 24)
            return Self(sheets: (offset..<end).map(item), signals: [], nextOffset: end < pages.count ? end : nil)
        }
        guard let index = pages.firstIndex(where: { $0.id == id }) else { throw EDAError.missing("sheet") }
        let sheet = pages[index], parent = parents[id], info = item(index)
        guard offset <= info.signals else { throw FloeError.validationFailed("Signal offset out of range") }
        let end = min(info.signals, offset + 24)
        let pins = Set(parent?.1.ports.map(\.name) ?? [])
        var signals = [Signal]()
        for label in sheet.labels.dropFirst(offset).prefix(end - offset) {
            let port = label.scope == .hierarchical
            signals.append(.init(id: label.id, name: label.name, scope: label.scope.rawValue, position: label.position,
                                 relatedSheetID: port ? parent?.0 : nil, paired: port ? pins.contains(label.name) : nil))
        }
        var base = sheet.labels.count
        for link in sheet.children {
            if base >= end { break }
            let skip = max(0, offset - base)
            base += link.ports.count
            if skip >= link.ports.count { continue }
            let child = pages.first { $0.id == link.childSheetID }
            let names = Set(child?.labels.filter { $0.scope == .hierarchical }.map(\.name) ?? [])
            for port in link.ports.dropFirst(skip).prefix(end - offset - signals.count) {
                signals.append(.init(id: port.id, name: port.name, scope: "pin", position: port.position,
                                     relatedSheetID: link.childSheetID, paired: names.contains(port.name)))
            }
        }
        return Self(sheets: [info], signals: signals, nextOffset: end < info.signals ? end : nil)
    }
}

@MainActor enum StudioElectronicsReviewRuntime {
    private struct Request: Decodable {
        let expectedRevision: String
        let sheetID: UUID?
        let sheetOffset: Int?
        let signalOffset: Int?
        let boardID: UUID?
        let variant: String?
        let modelID: String?
        let reference: EDALibraryReference?
        let componentIDs: [UUID]?
        let filter: EDALibraryReplacementFilter?
        let previewSourceSHA256: String?
        let previewSnapshotSHA256: String?
        let acceptedDifferences: [String]?
    }
    private struct Receipt<Result: Encodable>: Encodable {
        let projectID: UUID
        let action: String
        let revision: String
        let sourceSHA256: String
        let result: Result
        let openURL: String
    }
    private struct BatchResult: Encodable {
        let canApply: Bool
        let previewSourceSHA256: String
        let previewSnapshotSHA256: String
        let matchedComponents: Int
        let changedComponents: Int
        let requiredDifferenceCodes: [String]
        let blockingReasons: [String]
        let items: [EDALibraryBatchReplacementItem]
    }
    private struct CombinedInspection: Encodable {
        let selection: StudioElectronicsRuntime.Selection
        let production: EDAProductionReviewReport
    }

    static func run(record: PersonalContentRecord, directory: URL, action: String, inputJSON: String?,
                    context: ToolContext,
                    validateOwner: @escaping @MainActor @Sendable () async throws -> Void) async throws -> ToolExecutionOutput {
        let request = try decode(inputJSON, action: action)
        let cancellation = context.cancellation
        try cancellation.throwIfCancelled(); try await validateOwner()
        let saved = try await personalPreviewOffMain { try ElectronicsSavedSnapshot(id: record.id, directory: directory) }
        guard request.expectedRevision == String(saved.project.revision) else { throw PersonalContentError.changedDocument }
        if action == "eda.inspect", request.sheetID != nil || request.sheetOffset != nil {
            let id = request.sheetID, offset = request.sheetOffset ?? request.signalOffset ?? 0
            let page = try await personalPreviewOffMain {
                try StudioSheetInspection.page(in: saved.project, id: id, offset: offset)
            }
            try cancellation.throwIfCancelled(); try await validateOwner(); try saved.validate()
            return try output(record: record, action: action, saved: saved, value: page)
        }
        let embedded = ElectronicsProjectSnapshot.embeddedAssetsFromOriginal(directory: directory, projectID: record.id)

        if action == "eda.assets.inspect" || action == "eda.assets.repair" {
            if action == "eda.assets.repair" {
                guard !context.temporaryReadOnly else { throw PersonalContentError.invalidProject }
                let references = EDAPortableAssets.allReferences(in: saved.project).filter {
                    request.modelID == nil || $0.modelID == request.modelID
                }
                guard !references.isEmpty else { throw invalid("modelID", "no matching referenced model in this original") }
                for reference in references {
                    try cancellation.throwIfCancelled(); try await validateOwner(); try saved.validate()
                    try await ElectronicsProjectSnapshot.repair(reference: reference, embedded: embedded)
                }
                try cancellation.throwIfCancelled(); try await validateOwner(); try saved.validate()
            }
            let report = await ElectronicsProjectSnapshot.inspect(project: saved.project, embedded: embedded)
            try cancellation.throwIfCancelled(); try await validateOwner(); try saved.validate()
            return try output(record: record, action: action, saved: saved, value: report)
        }

        if action == "eda.library.previewBatchReplace" || action == "eda.library.batchReplace" {
            return try await batchReplace(record: record, directory: directory, action: action,
                request: request, embedded: embedded, saved: saved, context: context, validateOwner: validateOwner)
        }

        let boardID = try resolveBoard(request.boardID, project: saved.project)
        let variant = try resolveVariant(request.variant, project: saved.project)
        let project = saved.project
        let assetReport = await ElectronicsProjectSnapshot.inspect(project: project, embedded: embedded)
        let production = try await personalPreviewOffMain {
            try EDAProductionReview.review(project: project, boardID: boardID, variant: variant,
                embeddedAssets: embedded, assetReport: assetReport, cancelled: { cancellation.isCancelled })
        }
        try cancellation.throwIfCancelled(); try await validateOwner(); try saved.validate()
        if action == "eda.inspect" {
            let live = try StudioElectronicsRuntime.selection(id: record.id, directory: directory, savedProject: saved.project)
            return try output(record: record, action: action, saved: saved,
                value: CombinedInspection(selection: live, production: production))
        }
        return try output(record: record, action: action, saved: saved, value: production)
    }

    private static func batchReplace(record: PersonalContentRecord, directory: URL, action: String,
                                     request: Request, embedded: [EDAProjectAsset], saved: ElectronicsSavedSnapshot,
                                     context: ToolContext,
                                     validateOwner: @escaping @MainActor @Sendable () async throws -> Void) async throws -> ToolExecutionOutput {
        guard let reference = request.reference else { throw invalid("reference", "copy an exact reference from eda.library.search") }
        let library = try ElectronicsLibraryService.shared()
        _ = try await library.prepare()
        let snapshot = try await library.snapshot(reference)
        let cancellation = context.cancellation
        let plan = try await personalPreviewOffMain {
            try EDALibraryBatchReplacement.preview(snapshot: snapshot, componentIDs: request.componentIDs,
                filter: request.filter, project: saved.project, cancelled: { cancellation.isCancelled })
        }
        try cancellation.throwIfCancelled(); try await validateOwner(); try saved.validate()
        if action == "eda.library.previewBatchReplace" {
            return try output(record: record, action: action, saved: saved,
                value: BatchResult(canApply: plan.canApply, previewSourceSHA256: saved.digest,
                    previewSnapshotSHA256: try snapshot.sha256, matchedComponents: plan.items.count,
                    changedComponents: 0, requiredDifferenceCodes: plan.requiredDifferenceCodes,
                    blockingReasons: plan.blockingReasons, items: plan.items))
        }
        guard !context.temporaryReadOnly else { throw PersonalContentError.invalidProject }
        guard request.previewSourceSHA256 == saved.digest,
              request.previewSnapshotSHA256 == (try snapshot.sha256),
              let accepted = request.acceptedDifferences else {
            throw invalid("previewSourceSHA256/previewSnapshotSHA256/acceptedDifferences", "preview the same original, reference and selection first")
        }
        let session = try await ElectronicsProjectSession.open(id: record.id, directory: directory)
        try cancellation.throwIfCancelled(); try await validateOwner(); try saved.validate()
        guard session.workbench.project == saved.project, !session.workbench.conflictWithOriginal else {
            throw PersonalContentError.changedDocument
        }
        let changed = try await session.workbench.replaceBatchLibrary(plan, acceptedDifferences: Set(accepted),
            cancelled: { cancellation.isCancelled })
        await session.awaitPublication()
        let current = try await personalPreviewOffMain { try ElectronicsSavedSnapshot(id: record.id, directory: directory) }
        try cancellation.throwIfCancelled(); try await validateOwner()
        guard current.project.revision == session.workbench.revision,
              current.project.revision == saved.project.revision + 1,
              plan.componentIDs.allSatisfy({ id in
                  current.project.components.first(where: { $0.id == id })?.fields[EDALibraryProject.snapshotField] == (try? snapshot.sha256)
              }) else { throw PersonalContentError.changedDocument }
        return try output(record: record, action: action, saved: current,
            value: BatchResult(canApply: true, previewSourceSHA256: current.digest,
                previewSnapshotSHA256: try snapshot.sha256, matchedComponents: plan.items.count,
                changedComponents: changed.count, requiredDifferenceCodes: plan.requiredDifferenceCodes,
                blockingReasons: [], items: plan.items))
    }

    private static func output<T: Encodable>(record: PersonalContentRecord, action: String,
                                             saved: ElectronicsSavedSnapshot, value: T) throws -> ToolExecutionOutput {
        try StudioToolOutput.make(Receipt(projectID: record.id, action: action,
            revision: String(saved.project.revision), sourceSHA256: saved.digest, result: value,
            openURL: "floe://work/" + record.id.uuidString.lowercased()))
    }

    private static func resolveBoard(_ id: UUID?, project: EDAProject) throws -> UUID? {
        guard let id else { return project.boards.first?.id }
        guard project.boards.contains(where: { $0.id == id }) else { throw invalid("boardID", "absent from this original") }
        return id
    }

    private static func resolveVariant(_ variant: String?, project: EDAProject) throws -> String {
        let value = variant ?? (project.variants.contains("Default") ? "Default" : project.variants.first ?? "Default")
        guard project.variants.contains(value) else { throw invalid("variant", "absent from this original") }
        return value
    }

    private static func invalid(_ path: String, _ detail: String) -> FloeError {
        .validationFailed("inputJSON." + path + ": " + detail)
    }

    private static func decode(_ text: String?, action: String) throws -> Request {
        guard StudioElectronicsReviewContract.actions.contains(action), let text, text.utf8.count <= 262_144,
              let object = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else {
            throw invalid("$", "use the documented review request object")
        }
        let allowed: Set<String>
        switch action {
        case "eda.inspect" where object["sheetID"] != nil:
            guard object["sheetID"] is String else { throw invalid("sheetID", "expected a sheet UUID") }
            allowed = ["expectedRevision", "sheetID", "signalOffset"]
        case "eda.inspect" where object["sheetOffset"] != nil:
            guard !(object["sheetOffset"] is NSNull) else { throw invalid("sheetOffset", "expected an offset") }
            allowed = ["expectedRevision", "sheetOffset"]
        case "eda.inspect", "eda.production.review": allowed = ["expectedRevision", "boardID", "variant"]
        case "eda.assets.inspect": allowed = ["expectedRevision"]
        case "eda.assets.repair": allowed = ["expectedRevision", "modelID"]
        case "eda.library.previewBatchReplace": allowed = ["expectedRevision", "reference", "componentIDs", "filter"]
        default: allowed = ["expectedRevision", "reference", "componentIDs", "filter", "previewSourceSHA256", "previewSnapshotSHA256", "acceptedDifferences"]
        }
        if let unknown = Set(object.keys).subtracting(allowed).sorted().first {
            throw invalid(unknown, "unknown field for " + action)
        }
        if let filter = object["filter"] as? [String: Any] {
            let keys: Set<String> = ["value", "partNumber", "referencePrefix", "footprintID", "unassignedFootprintOnly"]
            if let unknown = Set(filter.keys).subtracting(keys).sorted().first { throw invalid("filter." + unknown, "unknown field") }
        }
        if let ref = object["reference"] as? [String: Any] {
            let keys: Set<String> = ["packageID", "version", "packageSHA256", "partID"]
            if let unknown = Set(ref.keys).subtracting(keys).sorted().first { throw invalid("reference." + unknown, "unknown field") }
        }
        if let raw = object["expectedRevision"] as? NSNumber, CFGetTypeID(raw) != CFBooleanGetTypeID() {
            var copy = object
            copy["expectedRevision"] = String(raw.int64Value)
            let data = try JSONSerialization.data(withJSONObject: copy)
            return try JSONDecoder().decode(Request.self, from: data)
        }
        return try JSONDecoder().decode(Request.self, from: Data(text.utf8))
    }
}
#endif
