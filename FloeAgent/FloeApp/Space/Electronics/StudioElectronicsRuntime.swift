// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import CoreFoundation
import ImageIO
import UniformTypeIdentifiers
import FloeCore
import FloeModels
import FloeTools
import FloeElectronicsCore
import FloeElectronicsUI

@MainActor enum StudioElectronicsRuntime {
    struct CrossProbeTarget: Encodable, Sendable {
        let context: String
        let contextID: UUID
        let objectID: UUID
        let componentID: UUID
        let unit: Int?
        let contextName: String
    }
    struct SelectedComponent: Encodable, Sendable {
        let componentID: UUID
        let reference: String
        let value: String
        let footprintID: UUID?
        let footprintName: String?
        let boardInstanceSelected: Bool
        let modelRenderKeys: [String]
    }
    struct Selection: Encodable, Sendable {
        let status: String
        let nativeRevision: String?
        let hasUnsavedChanges: Bool
        let conflictsWithOriginal: Bool
        let context: String?
        let contextID: UUID?
        let objectIDs: [UUID]
        let objectIDsTruncated: Bool
        let selectedComponents: [SelectedComponent]
        let crossProbeStatus: String
        let crossProbeTargets: [CrossProbeTarget]
        let crossProbeTargetsTruncated: Bool
    }
    static func selection(id: UUID, directory: URL, savedProject: EDAProject? = nil) throws -> Selection {
        guard let session = try ElectronicsProjectSession.existing(id: id, directory: directory) else {
            return .init(status: "noExistingNativeSession", nativeRevision: nil, hasUnsavedChanges: false, conflictsWithOriginal: false,
                context: nil, contextID: nil, objectIDs: [], objectIDsTruncated: false, selectedComponents: [],
                crossProbeStatus: "noExistingNativeSession", crossProbeTargets: [], crossProbeTargetsTruncated: false)
        }
        let value = session.workbench
        let kind: String?, contextID: UUID?
        switch value.selection.context {
        case .schematic(let id): kind = "schematic"; contextID = id
        case .board(let id): kind = "board"; contextID = id
        case .symbol(let id): kind = "symbolDefinition"; contextID = id
        case .footprint(let id): kind = "footprintDefinition"; contextID = id
        case nil: kind = nil; contextID = nil
        }
        let ids = value.selection.objectIDs.sorted { $0.uuidString < $1.uuidString }
        let probeStatus: String
        var probeTargets: [CrossProbeTarget] = []
        var probeTruncated = false
        if value.isClosed {
            probeStatus = "sessionClosed"
        } else if value.isDirty || value.conflictWithOriginal || savedProject.map({ $0 != value.project }) == true {
            probeStatus = "savedOriginalDiffersFromNativeSession"
        } else {
            do {
                let resolved = try EDACrossProbe.resolve(value.project, selection: value.selection)
                probeStatus = "availableReadOnlyTargets"
                probeTruncated = resolved.targets.count > 500
                probeTargets = resolved.targets.prefix(500).compactMap { target in
                    let kind: String, contextID: UUID
                    switch target.context {
                    case .board(let id): kind = "board"; contextID = id
                    case .schematic(let id): kind = "schematic"; contextID = id
                    default: return nil
                    }
                    return .init(context: kind, contextID: contextID, objectID: target.objectID,
                        componentID: target.componentID, unit: target.unit, contextName: target.contextName)
                }
            } catch { probeStatus = String(describing: error) }
        }
        let selectedComponents = selectedComponentSummaries(project: value.project, context: value.selection.context,
            objectIDs: value.selection.objectIDs, renderedKeys: Set(value.board3DRenderer.selectedFootprintIDs.compactMap { id in
                guard case .board(let boardID) = value.selection.context,
                      let definitionID = value.project.boards.first(where: { $0.id == boardID })?.footprints.first(where: { $0.id == id })?.definitionID,
                      let definition = value.project.footprints.first(where: { $0.id == definitionID }) else { return nil }
                return definition.modelReferences?.first?.renderKey
            }))
        return .init(status: "existingNativeSession", nativeRevision: String(value.revision), hasUnsavedChanges: value.isDirty,
            conflictsWithOriginal: value.conflictWithOriginal, context: kind, contextID: contextID,
            objectIDs: Array(ids.prefix(500)), objectIDsTruncated: ids.count > 500, selectedComponents: selectedComponents,
            crossProbeStatus: probeStatus, crossProbeTargets: probeTargets, crossProbeTargetsTruncated: probeTruncated)
    }
    private struct Receipt: Encodable {
        let projectID: UUID
        let action: String
        let revision: String
        let sourceSHA256: String
        let summary: [String: String]
        let resultJSON: String?
        let limitations: [String]
        let openURL: String
        var textPreview: String? = nil
    }
    private struct Computation: Sendable {
        let files: [EDAExchangeFile]
        let summary: [String: String]
        let limitations: [String]
    }
    static func run(record: PersonalContentRecord, directory: URL, action: String, inputJSON: String?, context: ToolContext,
                    validateOwner: @escaping @MainActor @Sendable () async throws -> Void) async throws -> ToolExecutionOutput {
        if StudioElectronicsReviewContract.actions.contains(action) {
            return try await StudioElectronicsReviewRuntime.run(record: record, directory: directory, action: action, inputJSON: inputJSON, context: context, validateOwner: validateOwner)
        }
        if StudioElectronicsLibraryContract.actions.contains(action) {
            return try await StudioElectronicsLibraryRuntime.run(record: record, directory: directory, action: action, inputJSON: inputJSON, context: context, validateOwner: validateOwner)
        }
        guard StudioElectronicsContract.runActions.contains(action) else { throw FloeError.validationFailed("Read electronicsCapabilities.runActions for implemented operations") }
        let allowed: Set<String>
        switch action {
        case "eda.export": allowed = ["expectedRevision", "boardID", "format", "variant", "gerberLayers", "sheetIDs"]
        case "eda.backAnnotation": allowed = ["expectedRevision", "boardID", "preview", "references", "values", "footprintAssignments", "previewSourceSHA256", "offset", "limit"]
        case "eda.drc", "eda.forwardAnnotation", "eda.refillCopper": allowed = ["expectedRevision", "boardID"]
        default: allowed = ["expectedRevision"]
        }
        let input = try options(inputJSON, allowed: allowed)
        try context.cancellation.throwIfCancelled(); try await validateOwner()
        var saved = try await personalPreviewOffMain { try ElectronicsSavedSnapshot(id: record.id, directory: directory) }
        guard String(saved.project.revision) == input.revision else { throw PersonalContentError.changedDocument }
        let boardID = try board(input.object["boardID"], project: saved.project)
        if action == "eda.backAnnotation" {
            guard let boardID else { throw FloeError.validationFailed("This original has no PCB board") }
            let previewOnly = try annotationBoolean(input.object, "preview")
            let fields = EDABackAnnotationOptions(references: try annotationBoolean(input.object, "references"),
                values: try annotationBoolean(input.object, "values"),
                footprintAssignments: try annotationBoolean(input.object, "footprintAssignments"))
            let offset = try annotationInteger(input.object, "offset", fallback: 0, range: 0...1_000_000)
            let limit = try annotationInteger(input.object, "limit", fallback: 20, range: 1...50)
            let source = saved, cancellation = context.cancellation
            let plan = try await personalPreviewOffMain {
                try EDABackAnnotation.plan(source.project, boardID: boardID, options: fields, cancelled: { cancellation.isCancelled })
            }
            try context.cancellation.throwIfCancelled(); try await validateOwner(); try source.validate()
            if !previewOnly {
                guard let digest = input.object["previewSourceSHA256"] as? String, digest == source.digest else {
                    throw FloeError.validationFailed("Preview this original first; apply requires its exact previewSourceSHA256, expectedRevision, boardID and field switches")
                }
                let session = try await ElectronicsProjectSession.open(id: record.id, directory: directory)
                try context.cancellation.throwIfCancelled(); try await validateOwner(); try source.validate()
                try await session.workbench.backAnnotation(plan, cancelled: { cancellation.isCancelled })
                await session.awaitPublication()
                saved = try await personalPreviewOffMain { try ElectronicsSavedSnapshot(id: record.id, directory: directory) }
                try context.cancellation.throwIfCancelled(); try await validateOwner()
            }
            let page = BackAnnotationPage(plan.preview, offset: offset, limit: limit, applied: !previewOnly)
            return try StudioToolOutput.make(Receipt(projectID: record.id, action: action, revision: String(saved.project.revision),
                sourceSHA256: saved.digest,
                summary: ["boardID": boardID.uuidString, "status": previewOnly ? "preview" : "applied",
                          "changedComponents": String(plan.preview.changes.count), "canApply": String(plan.preview.canApply)],
                resultJSON: String(decoding: try encoded(page), as: UTF8.self),
                limitations: ["Synchronizes linked reference/value/footprint assignments only; does not infer links or change net wiring. Use studio.read for complete original records."],
                openURL: "floe://work/" + record.id.uuidString.lowercased()))
        }
        if action == "eda.refillCopper" {
            guard let boardID else { throw FloeError.validationFailed("This original has no PCB board") }
            let session = try await ElectronicsProjectSession.open(id: record.id, directory: directory)
            try context.cancellation.throwIfCancelled(); try await validateOwner(); try saved.validate()
            let cancellation = context.cancellation
            let report: EDACopperFillReport
            do {
                report = try await session.workbench.refillCopper(boardID:boardID,expectedRevision:saved.project.revision,
                    cancelled:{cancellation.isCancelled})
            } catch let failure as EDACopperFillFailure {
                throw FloeError.validationFailed("Copper refill refused: " + String(decoding:try encoded(failure.issues),as:UTF8.self))
            }
            await session.awaitPublication()
            saved = try await personalPreviewOffMain { try ElectronicsSavedSnapshot(id: record.id, directory: directory) }
            try context.cancellation.throwIfCancelled(); try await validateOwner()
            guard report.resultRevision == saved.project.revision else { throw PersonalContentError.changedDocument }
            return try StudioToolOutput.make(Receipt(projectID:record.id,action:action,revision:String(saved.project.revision),
                sourceSHA256:saved.digest,summary:["boardID":boardID.uuidString,"zones":String(report.zones.count),
                    "polygons":String(report.zones.reduce(0){$0+$1.polygonCount})],
                resultJSON:String(decoding:try encoded(report),as:UTF8.self),limitations:report.limitations,
                openURL:"floe://work/"+record.id.uuidString.lowercased()))
        }
        if action == "eda.forwardAnnotation" {
            guard let boardID else { throw FloeError.validationFailed("This original has no PCB board") }
            let source = saved, cancellation = context.cancellation
            let plan: EDAForwardAnnotationPlan
            do {
                plan = try await personalPreviewOffMain {
                    try EDAForwardAnnotation.plan(source.project, boardID: boardID, cancelled: { cancellation.isCancelled })
                }
            } catch {
                throw FloeError.validationFailed("PCB synchronization could not be planned: "
                    + ((error as? LocalizedError)?.errorDescription ?? String(describing: error)))
            }
            try context.cancellation.throwIfCancelled(); try await validateOwner(); try source.validate()
            guard plan.canApply else {
                throw FloeError.validationFailed(forwardAnnotationBlocker(plan, project: source.project))
            }
            let session = try await ElectronicsProjectSession.open(id: record.id, directory: directory)
            try context.cancellation.throwIfCancelled(); try await validateOwner(); try saved.validate()
            try await session.workbench.forwardAnnotation(plan: plan)
            await session.awaitPublication()
            saved = try await personalPreviewOffMain { try ElectronicsSavedSnapshot(id: record.id, directory: directory) }
            try context.cancellation.throwIfCancelled(); try await validateOwner()
            guard saved.project.revision == session.workbench.revision,
                  saved.project.boards.first(where: { $0.id == boardID }) == plan.updatedBoard else {
                throw PersonalContentError.changedDocument
            }
            return try StudioToolOutput.make(Receipt(projectID: record.id, action: action, revision: String(saved.project.revision),
                sourceSHA256: saved.digest, summary: ["boardID": boardID.uuidString,
                    "footprints": String(plan.updatedBoard.footprints.count),
                    "addedComponents": String(plan.addedComponentIDs.count),
                    "orphanedFootprints": String(plan.orphanedFootprintIDs.count)],
                resultJSON: nil, limitations: ["Routed physical objects are retained; inspect the actual synchronization result and DRC."],
                openURL: "floe://work/" + record.id.uuidString.lowercased()))
        }
        let source = saved, cancellation = context.cancellation
        let format: EDAExportFormat?
        if action == "eda.export" {
            guard let raw = input.object["format"] as? String, let value = EDAExportFormat(rawValue: raw) else {
                throw FloeError.validationFailed("eda.export inputJSON.format must be one of " + EDAExportFormat.allCases.map(\.rawValue).joined(separator: ", "))
            }
            format = value
        } else { format = nil }
        let schematic = try schematicScope(input.object, format: format, project: source.project)
        let gerberLayers:[String]?
        if let raw=input.object["gerberLayers"]{
            guard let values=raw as? [String],(1...8).contains(values.count) else{throw FloeError.validationFailed("inputJSON.gerberLayers must be 1...8 supported layer IDs")}
            gerberLayers=values
        }else{gerberLayers=nil}
        let variant = input.object["variant"] as? String
            ?? (source.project.variants.contains("Default") ? "Default" : source.project.variants.first ?? "Default")
        if input.object["variant"] != nil && !(input.object["variant"] is String) { throw FloeError.validationFailed("inputJSON.variant must be a string") }
        let task = Task.detached(priority: .userInitiated) { () throws -> Computation in
            let cancelled: @Sendable () -> Bool = { cancellation.isCancelled || Task.isCancelled }
            switch action {
            case "eda.erc":
                let report = try EDAERC.check(source.project, cancelled: cancelled), bytes = try encoded(report)
                return .init(files: [.init(name: "ERC.json", mimeType: "application/json", data: bytes)], summary: ["issues": String(report.issues.count)], limitations: [])
            case "eda.drc":
                guard let boardID else { throw FloeError.validationFailed("This original has no PCB board") }
                let report = try EDADRC.check(source.project, boardID: boardID, cancelled: cancelled), bytes = try encoded(report)
                return .init(files: [.init(name: "DRC.json", mimeType: "application/json", data: bytes)],
                    summary: ["issues": String(report.issues.count), "supportedChecksComplete": String(report.isCompleteForSupportedChecks), "boardID": boardID.uuidString],
                    limitations: report.excludedChecks + report.coverage.flatMap(\.limitationCodes))
            case "eda.netlist":
                let result = try EDAExchange.export(source.project, format: .netlist, cancelled: cancelled)
                return .init(files: result.files, summary: [:], limitations: result.limitations)
            case "eda.export":
                guard let format else { throw PersonalContentError.invalidProject }
                do {
                    if let schematic {
                        let pages = try schematic.pages(in: source.project)
                        try preflightPages(pages.map(\.name), context: context)
                    }
                    let result = try EDAExchange.export(source.project, format: format, boardID: boardID, variant: variant,
                                                        gerberLayers: gerberLayers, schematic: schematic, cancelled: cancelled)
                    if schematic != nil {
                        try preflightPages(result.files.map(\.name), rendered: result.files, context: context)
                    }
                    return .init(files: result.files, summary: ["format": format.rawValue, "files": String(result.files.count), "boardID": boardID?.uuidString ?? ""], limitations: result.limitations)
                } catch let failure as EDAManufacturingFailure {
                    let details = String(decoding: try encoded(failure.issues), as: UTF8.self)
                    throw FloeError.validationFailed("Manufacturing export requires explicit supported design data: " + details)
                }
            default: throw PersonalContentError.invalidProject
            }
        }
        let result = try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
        let validate: @MainActor @Sendable () async throws -> Void = {
            try context.cancellation.throwIfCancelled(); try Task.checkCancellation(); try await validateOwner(); try source.validate()
        }
        try await validate()
        let outputRoot = directory.appendingPathComponent("Electronics/Exports", isDirectory: true)
        if FileManager.default.fileExists(atPath: outputRoot.path) {
            let attributes = try outputRoot.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
            guard attributes.isDirectory == true, attributes.isSymbolicLink != true else { throw PersonalContentError.changedDocument }
        } else { try FileManager.default.createDirectory(at: outputRoot, withIntermediateDirectories: false) }
        guard outputRoot == outputRoot.resolvingSymlinksInPath().standardizedFileURL else { throw PersonalContentError.changedDocument }
        let stage = outputRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: stage) }
        var files: [RunOutputFile] = []
        var names = Set<String>()
        for file in result.files {
            guard names.insert(file.name.lowercased()).inserted, !file.data.isEmpty,
                  file.data.count <= RunOutputCaps.standard.perFileBytes,
                  RunOutputFile.isValidDisplayName(file.name) else { throw PersonalContentError.invalidProject }
            try await validate()
            guard !file.name.isEmpty, file.name == (file.name as NSString).lastPathComponent, file.name != ".", file.name != ".." else { throw PersonalContentError.invalidProject }
            let url = stage.appendingPathComponent(file.name)
            try await personalPreviewOffMain { try file.data.write(to: url, options: .withoutOverwriting) }
            try await personalPreviewOffMain {
                let staged = try PersonalPreviewFile(root: stage, url: url, maximumBytes: file.data.count)
                try staged.verifyHash(FloeDigest.sha256Hex(file.data))
            }
        }
        // No snapshot is attempted until every legacy export has passed staging.
        for file in result.files {
            let url = stage.appendingPathComponent(file.name)
            let output = try await StudioResultPublication.publish(file: url, projectRoot: directory, action: action, fileKey: file.name, context: context, validateSource: validate)
            files.append(output.file)
        }
        try await validate()
        let inline = result.files.count == 1 && result.files[0].mimeType == "application/json" && result.files[0].data.count <= 48_000
            ? String(decoding: result.files[0].data, as: UTF8.self) : nil
        // A single small BOM CSV is also read back inline so the assistant can
        // verify the actual exported rows, not just a filename receipt.
        let inlineText = result.files.count == 1 && result.files[0].mimeType == "text/csv" && result.files[0].data.count <= 48_000
            ? String(decoding: result.files[0].data, as: UTF8.self) : nil
        var output = try StudioToolOutput.make(Receipt(projectID: record.id, action: action, revision: String(source.project.revision), sourceSHA256: source.digest,
            summary: result.summary.merging(["files": String(files.count)], uniquingKeysWith: { _, new in new }),
            resultJSON: inline, limitations: result.limitations, openURL: "floe://work/" + record.id.uuidString.lowercased(), textPreview: inlineText))
        output.outputFiles = files
        return output
    }
    static func inspectFrame(record: PersonalContentRecord, directory: URL, inputJSON: String?, context: ToolContext,
        validateOwner: @escaping @MainActor @Sendable () async throws -> Void) async throws -> ToolExecutionOutput {
        guard !context.temporaryReadOnly else { throw PersonalContentError.invalidProject }
        let input = try options(inputJSON, allowed: ["expectedRevision", "boardID", "sheetID", "maximumPixelSize"])
        try context.cancellation.throwIfCancelled(); try await validateOwner()
        let saved = try await personalPreviewOffMain { try ElectronicsSavedSnapshot(id: record.id, directory: directory) }
        guard String(saved.project.revision) == input.revision else { throw PersonalContentError.changedDocument }
        guard input.object["boardID"] == nil || input.object["sheetID"] == nil else { throw FloeError.validationFailed("Choose one boardID or sheetID") }
        let selection: EDADocumentContext?
        if input.object["boardID"] != nil, let id = try board(input.object["boardID"], project: saved.project) { selection = .board(boardID: id) }
        else if let raw = input.object["sheetID"] {
            guard let text = raw as? String, let id = UUID(uuidString: text), saved.project.sheets.contains(where: { $0.id == id }) else { throw FloeError.validationFailed("inputJSON.sheetID is absent from this original") }
            selection = .schematic(sheetID: id)
        } else { selection = nil }
        let size = input.object["maximumPixelSize"] as? Int ?? 1_024
        guard (64...1_024).contains(size), input.object["maximumPixelSize"] == nil || input.object["maximumPixelSize"] is Int else { throw FloeError.validationFailed("maximumPixelSize must be 64...1024") }
        let bytes = try ElectronicsSnapshotRenderer.png(saved, context: selection, maximumPixelSize: size)
        try context.cancellation.throwIfCancelled(); try await validateOwner(); try saved.validate()
        let artifact = try await StudioResultPublication.imageArtifact(bytes, context: context)
        try context.cancellation.throwIfCancelled(); try await validateOwner(); try saved.validate()
        struct FrameReceipt: Encodable { let projectID: UUID; let revision: String; let sourceSHA256: String; let artifact: ToolArtifactReference; let semantics: String }
        var output = try StudioToolOutput.make(FrameReceipt(projectID: record.id, revision: String(saved.project.revision), sourceSHA256: saved.digest,
            artifact: artifact, semantics: "Actual saved 2D native schematic/PCB drawing, not a UI screenshot or fabrication/3D clearance proof."))
        output.artifacts = [artifact]
        return output
    }
    private nonisolated static func encoded<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }
    private struct BackAnnotationPage: Encodable {
        struct Change: Encodable {
            let componentID: UUID
            let footprintID: UUID
            let fields: [String]
        }
        struct Issue: Encodable {
            let code: EDABackAnnotationIssue.Code
            let blocking: Bool
            let componentID: UUID?
            let footprintID: UUID?
        }
        let options: EDABackAnnotationOptions
        let sourceRevision: String
        let applied: Bool
        let canApply: Bool
        let totalChanges: Int
        let totalIssues: Int
        let offset: Int
        let limit: Int
        let nextOffset: Int?
        let changes: [Change]
        let issues: [Issue]
        init(_ value: EDABackAnnotationPreview, offset: Int, limit: Int, applied: Bool) {
            options = value.options; sourceRevision = value.revision; self.applied = applied; canApply = value.canApply
            totalChanges = value.changes.count; totalIssues = value.issues.count
            self.offset = offset; self.limit = limit
            let next = offset + limit
            nextOffset = next < max(totalChanges, totalIssues) ? next : nil
            changes = value.changes.dropFirst(offset).prefix(limit).map { change in
                var fields: [String] = []
                if change.before.reference != change.after.reference { fields.append("references") }
                if change.before.value != change.after.value { fields.append("values") }
                if change.before.footprintID != change.after.footprintID { fields.append("footprintAssignments") }
                return .init(componentID: change.id, footprintID: change.footprintID, fields: fields)
            }
            issues = value.issues.dropFirst(offset).prefix(limit).map {
                .init(code: $0.code, blocking: $0.blocking, componentID: $0.componentID, footprintID: $0.footprintID)
            }
        }
    }
    private static func selectedComponentSummaries(project: EDAProject, context: EDADocumentContext?,
                                                   objectIDs: Set<UUID>, renderedKeys: Set<String>) -> [SelectedComponent] {
        guard objectIDs.count <= 500 else { return [] }
        var components: [EDAComponent] = []
        switch context {
        case .schematic(let sheetID):
            let ids = Set(project.sheets.first(where: { $0.id == sheetID })?.symbols.filter { objectIDs.contains($0.id) }.map(\.componentID) ?? [])
            components = project.components.filter { ids.contains($0.id) }
        case .board(let boardID):
            let ids = Set(project.boards.first(where: { $0.id == boardID })?.footprints.filter { objectIDs.contains($0.id) }.compactMap(\.componentID) ?? [])
            components = project.components.filter { ids.contains($0.id) }
        default: return []
        }
        return components.prefix(500).map { component in
            let definition = component.footprintID.flatMap { id in project.footprints.first(where: { $0.id == id }) }
            return SelectedComponent(componentID: component.id, reference: component.reference, value: component.value,
                footprintID: component.footprintID, footprintName: definition?.name,
                boardInstanceSelected: caseIsBoard(context),
                modelRenderKeys: (definition?.modelReferences ?? []).map(\.renderKey).filter { renderedKeys.isEmpty || renderedKeys.contains($0) })
        }
    }
    private static func caseIsBoard(_ context: EDADocumentContext?) -> Bool {
        if case .board = context { return true }
        return false
    }

    private static func forwardAnnotationBlocker(_ plan: EDAForwardAnnotationPlan, project: EDAProject) -> String {
        let chinese = FloeL10n.isChinese
        func labels(_ ids: [UUID], reference: (UUID) -> String?) -> String {
            let names = ids.prefix(12).map { id in
                let value = reference(id)?.trimmingCharacters(in: .whitespacesAndNewlines)
                return String((value?.isEmpty == false ? value! : id.uuidString).prefix(120))
            }.joined(separator: ", ")
            return names + (ids.count > 12 ? (chinese ? " 等\(ids.count)项" : " (\(ids.count) total)") : "")
        }
        var reasons: [String] = []
        if !plan.missingFootprintComponentIDs.isEmpty {
            let names = labels(plan.missingFootprintComponentIDs) { id in project.components.first { $0.id == id }?.reference }
            reasons.append((chinese ? "请先为这些元件选择封装：" : "Assign footprints to: ") + names)
        }
        if !plan.conflictingNetIDs.isEmpty {
            let names = plan.conflictingNetIDs.prefix(12).map { String($0.prefix(120)) }.joined(separator: ", ")
            reasons.append((chinese ? "请先处理已有布线的网络冲突：" : "Resolve routed net conflicts: ") + names)
        }
        if !plan.lockedFootprintIDs.isEmpty {
            let names = labels(plan.lockedFootprintIDs) { id in plan.updatedBoard.footprints.first { $0.id == id }?.reference }
            reasons.append((chinese ? "请先解锁需要更改的封装：" : "Unlock footprints that need changes: ") + names)
        }
        return (chinese ? "PCB同步尚未完成。" : "PCB synchronization is not ready. ") + reasons.joined(separator: "; ")
    }
    private static func annotationBoolean(_ input: [String: Any], _ key: String) throws -> Bool {
        guard let raw = input[key] else { return true }
        guard let number = raw as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
            throw FloeError.validationFailed("inputJSON.\(key) must be a boolean")
        }
        return number.boolValue
    }
    private static func annotationInteger(_ input: [String: Any], _ key: String, fallback: Int, range: ClosedRange<Int>) throws -> Int {
        guard let raw = input[key] else { return fallback }
        guard let value = raw as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
              value.doubleValue.isFinite, value.doubleValue >= Double(range.lowerBound), value.doubleValue <= Double(range.upperBound),
              value.doubleValue == Double(value.int64Value) else {
            throw FloeError.validationFailed("inputJSON.\(key) must be an integer in \(range.lowerBound)...\(range.upperBound)")
        }
        return value.intValue
    }
    private nonisolated static func schematicScope(_ input: [String: Any], format: EDAExportFormat?,
                                                  project: EDAProject) throws -> EDASchematicExport? {
        guard format == .schematicSVG else {
            guard input["sheetIDs"] == nil else {
                throw FloeError.validationFailed("sheetIDs requires schematicSVG")
            }
            return nil
        }
        let ids: [UUID]?
        if let raw = input["sheetIDs"] {
            guard let values = raw as? [String], !values.isEmpty else {
                throw FloeError.validationFailed("Provide one or more sheet UUIDs, or omit sheetIDs for all pages")
            }
            ids = try values.map {
                guard let id = UUID(uuidString: $0) else { throw FloeError.validationFailed("Invalid sheet UUID") }
                return id
            }
        } else { ids = nil }
        guard (ids?.count ?? project.sheets.count) <= RunOutputCaps.standard.perRunFiles else {
            throw FloeError.validationFailed("Select fewer sheets. One run supports up to \(RunOutputCaps.standard.perRunFiles) outputs including previous files.")
        }
        // options() and the original's revision have already been checked.
        return EDASchematicExport(revision: project.revision, sheetIDs: ids)
    }

    private nonisolated static func preflightPages(_ names: [String], rendered: [EDAExchangeFile]? = nil,
                                                  context: ToolContext) throws {
        try Task.checkCancellation()
        let slots = names.map { StudioResultPublication.fileSlot(action: "eda.export", name: $0) }
        let entries = try rendered?.enumerated().map { index, file in
            try context.cancellation.throwIfCancelled()
            try Task.checkCancellation()
            let type = UTType(filenameExtension: (file.name as NSString).pathExtension)
            return RunOutputPublicationEntry(displayName: file.name, slot: slots[index],
                mimeType: type?.preferredMIMEType ?? "application/octet-stream", uti: type?.identifier,
                byteCount: file.data.count, sha256: file.sha256)
        }
        do {
            try RunOutputSnapshotStore.preflight(slots: slots, entries: entries, using: context)
        } catch RunOutputSnapshotError.overCap {
            throw FloeError.validationFailed("Not enough output capacity. Select fewer sheets or use a new run if this run is full.")
        }
    }

    private static func options(_ json: String?, allowed: Set<String>) throws -> (revision: String, object: [String: Any]) {
        guard let json, json.utf8.count <= 256 * 1_024,
              let object = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any], Set(object.keys).isSubset(of: allowed) else {
            throw FloeError.validationFailed("inputJSON requires expectedRevision and only this action's documented fields; no host paths")
        }
        let revision: String
        if let text = object["expectedRevision"] as? String { revision = text }
        else if let number = object["expectedRevision"] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(), number.doubleValue >= 0,
                number.doubleValue <= 9_007_199_254_740_991, number.doubleValue == Double(number.int64Value) { revision = String(number.int64Value) }
        else { throw FloeError.validationFailed("inputJSON.expectedRevision must be the exact revision from studio.read, preferably a string") }
        guard revision.range(of: "^(0|[1-9][0-9]*)$", options: .regularExpression) != nil, UInt64(revision) != nil else { throw PersonalContentError.changedDocument }
        return (revision, object)
    }
    private static func board(_ raw: Any?, project: EDAProject) throws -> UUID? {
        guard let raw else { return project.boards.first?.id }
        guard let text = raw as? String, let id = UUID(uuidString: text), project.boards.contains(where: { $0.id == id }) else {
            throw FloeError.validationFailed("inputJSON.boardID is absent from this original")
        }
        return id
    }
}
#endif
