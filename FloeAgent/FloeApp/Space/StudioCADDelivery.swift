// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import FloeCore
import FloeCAD
import FloeManufacturingCore
import FloeManufacturingNC
import FloeNCProgram
import FloeManufacturingUI

/// Read-only CAD/CAM review and verified local delivery. Every check reuses
/// the live native CAD/manufacturing services; export only writes new files
/// into the caller's empty private staging directory and never connects to a
/// machine, saves an editor, or synchronizes changed CAD geometry implicitly.
@MainActor enum StudioCADDelivery {
    private enum Area: String {
        case cad, cam
        init(_ raw: String) throws {
            guard let value = Self(rawValue: raw) else { throw PersonalContentError.invalidProject }
            self = value
        }
    }

    private struct DocumentPin: Equatable {
        let revision: Int
        let changeCount: Int
        let contentSHA256: String
        let modelSHA256: String
        let unsaved: Bool

        @MainActor init(_ document: FloeCADDocument) {
            revision = document.revision
            changeCount = document.exchangeChangeCount
            contentSHA256 = document.contentSHA256
            modelSHA256 = document.modelSHA256
            unsaved = document.hasUnsavedChanges
        }

        @MainActor func check(_ document: FloeCADDocument) throws {
            guard !document.isClosed, self == DocumentPin(document) else {
                throw PersonalContentError.changedDocument
            }
        }
    }

    private struct SketchSummary {
        let id: UUID
        let name: String
        let entityCount: Int
        let row: [String: Any]
    }

    // MARK: - Public contract used by StudioDeliveryCenter

    static func inspect(record: PersonalContentRecord, directory: URL, area: String) async throws -> [StudioDeliveryFinding] {
        let target = try Area(area)
        try Task.checkCancellation()
        try PersonalLibraryFileActions.requireAvailable(record.id)
        let document = try await PersonalCADSessions.open(id: record.id, directory: directory)
        switch target {
        case .cad:
            guard record.kind == .cad3D || record.kind == .cad2D else { throw PersonalContentError.invalidProject }
            return try await inspectCAD(document: document, record: record)
        case .cam:
            guard record.kind == .cad3D else {
                return [.init("unsupportedKind", .blocker, "cam", nil,
                              "切削加工需要三维工程。", "Machining requires a 3D project.")]
            }
            return try await inspectCAM(document: document, record: record, directory: directory)
        }
    }

    static func fingerprint(record: PersonalContentRecord, directory: URL, area: String) async throws -> String {
        let target = try Area(area)
        try Task.checkCancellation()
        try PersonalLibraryFileActions.requireAvailable(record.id)
        let document = try await PersonalCADSessions.open(id: record.id, directory: directory)
        guard !document.isClosed else { throw PersonalContentError.changedDocument }
        let pin = DocumentPin(document)
        let geometry = geometryToken(document, kind: record.kind)
        switch target {
        case .cad:
            guard record.kind == .cad3D || record.kind == .cad2D else { throw PersonalContentError.invalidProject }
            struct Token: Encodable {
                let kind: String, revision: Int, changeCount: Int, contentSHA256: String, modelSHA256: String
                let unsaved: Bool, geometry: String, drawings: String
            }
            return StudioToolOutput.hash(try StudioToolOutput.data(Token(
                kind: record.kind.rawValue, revision: pin.revision, changeCount: pin.changeCount,
                contentSHA256: pin.contentSHA256, modelSHA256: pin.modelSHA256, unsaved: pin.unsaved,
                geometry: geometry, drawings: drawingToken(document))))
        case .cam:
            guard record.kind == .cad3D else { throw PersonalContentError.invalidProject }
            let manufacturing = directory.appendingPathComponent("Manufacturing", isDirectory: true)
            struct Token: Encodable {
                let revision: Int, changeCount: Int, contentSHA256: String, modelSHA256: String
                let unsaved: Bool, geometry: String
                let study: String?, artifact: String?, baseline: String?
                let sourceUpdate: Bool, state: String, postSHA256: String?
            }
            guard let model = try ManufacturingSessions.readExistingCAD(
                document: document, directory: manufacturing, ownerID: record.id) else {
                return StudioToolOutput.hash(try StudioToolOutput.data(Token(
                    revision: pin.revision, changeCount: pin.changeCount, contentSHA256: pin.contentSHA256,
                    modelSHA256: pin.modelSHA256, unsaved: pin.unsaved, geometry: geometry,
                    study: nil, artifact: nil, baseline: nil, sourceUpdate: false,
                    state: "missing", postSHA256: try postOptionsHash(in: manufacturing))))
            }
            guard !model.isBusy else { throw PersonalFileActionError.busy }
            let lease = try model.storageLeaseProvider?()
            defer { withExtendedLifetime(lease) {} }
            // Settle live CAD invalidation before reading the artifact slot so
            // StudioDeliveryCenter's token -> inspect -> recheck stays identical.
            try? await ManufacturingSessions.validateCADSource(document: document, model: model, ownerID: record.id)
            try Task.checkCancellation()
            let token = Token(
                revision: pin.revision, changeCount: pin.changeCount, contentSHA256: pin.contentSHA256,
                modelSHA256: pin.modelSHA256, unsaved: pin.unsaved, geometry: geometry,
                study: try model.study.fingerprint(), artifact: model.artifact?.inputSHA256,
                baseline: try model.deliveryBaseline?.fingerprint(), sourceUpdate: model.requiresSourceUpdate,
                state: String(describing: model.state), postSHA256: try postOptionsHash(in: manufacturing))
            try pin.check(document)
            return StudioToolOutput.hash(try StudioToolOutput.data(token))
        }
    }

    static func export(record: PersonalContentRecord, directory: URL, area: String,
                       destination: URL) async throws -> [URL] {
        try await export(record: record, directory: directory, area: area, destination: destination, draft: false)
    }

    /// Formal delivery (`draft: false`) refuses every blocker and requires
    /// complete, current results. A draft (`draft: true`) writes readable,
    /// `Draft-`-prefixed standalone files for the actual available geometry or
    /// study into the empty staging directory; report and toolpath still share
    /// one study fingerprint, and nothing is saved or sent to a machine.
    static func export(record: PersonalContentRecord, directory: URL, area: String,
                       destination: URL, draft: Bool = false) async throws -> [URL] {
        let target = try Area(area)
        try Task.checkCancellation()
        let staging = try prepareDestination(destination, projectDirectory: directory)
        let issues = try await inspect(record: record, directory: directory, area: area)
        if !draft, let blocker = issues.first(where: { $0.severity == .blocker }) {
            throw FloeError.validationFailed(IDELanguageRunText.t(
                "请先处理检查中的问题再导出：\(blocker.zh)",
                "Resolve the review issue before exporting: \(blocker.en)"))
        }
        let document = try await PersonalCADSessions.open(id: record.id, directory: directory)
        let pin = DocumentPin(document)
        guard !document.isClosed, draft || !pin.unsaved else { throw PersonalContentError.changedDocument }
        let files: [URL]
        switch target {
        case .cad:
            files = try await exportCAD(document: document, record: record, destination: staging, draft: draft)
        case .cam:
            files = try await exportCAM(document: document, record: record, directory: directory, destination: staging, draft: draft)
        }
        guard draft || !files.isEmpty else { throw PersonalContentError.invalidProject }
        try pin.check(document)
        try PersonalLibraryFileActions.requireAvailable(record.id)
        return files
    }

    // MARK: - CAD read-only inspection

    private static func target(_ kind: StudioDeliveryTarget.Kind, record: PersonalContentRecord,
                               id: UUID? = nil, key: String? = nil, containerID: UUID? = nil,
                               linkedIDs: [UUID] = [], label: String? = nil) -> StudioDeliveryTarget {
        let surface: String
        switch record.kind {
        case .cad2D: surface = "cad2D"
        case .electronics: surface = "electronics"
        case .printing: surface = "printing"
        default: surface = "cad3D"
        }
        return StudioDeliveryTarget(kind: kind, projectID: record.id, id: id, key: key,
                                    containerID: containerID, linkedIDs: linkedIDs,
                                    label: label, surface: surface)
    }

    private static func inspectCAD(document: FloeCADDocument, record: PersonalContentRecord) async throws -> [StudioDeliveryFinding] {
        let area = "cad"
        if document.isClosed {
            return [.init("closed", .blocker, area, nil, "工程已关闭，请重新打开。", "The project is closed. Reopen it.",
                          target: target(.project, record: record))]
        }
        var issues: [StudioDeliveryFinding] = []
        if document.hasUnsavedChanges {
            issues.append(.init("unsavedChanges", .blocker, area, nil,
                                "工程有未保存的修改，请先保存后再导出。", "The project has unsaved edits. Save it before exporting.",
                                target: target(.project, record: record)))
        }
        let summary = document.summary()
        if summary.bodyCount == 0 && summary.sketchCount == 0 {
            issues.append(.init("empty", .blocker, area, nil,
                                "工程为空，请先添加草图或实体。", "The project is empty. Add a sketch or solid first.",
                                target: target(.project, record: record)))
        }

        // Same native structural projection used by studio.read geometryCheck.
        let check = StudioCADNativeOperations.geometryCheck(document)
        for row in check["rebuildErrors"] as? [[String: Any]] ?? [] {
            let name = row["feature"] as? String ?? "Feature"
            let detail = row["error"] as? String ?? ""
            let featureID = uuid(row["featureID"])
            issues.append(.init("feature.rebuild", .blocker, area, featureID,
                                "特征「\(name)」重建失败：\(detail)", "Feature \"\(name)\" failed to rebuild: \(detail)",
                                target: target(.feature, record: record, id: featureID, label: name)))
        }
        for row in check["issues"] as? [[String: Any]] ?? [] {
            let kind = row["kind"] as? String ?? ""
            let body = row["body"] as? String ?? ""
            let id = uuid(row["bodyID"])
            let bodyTarget = target(.part, record: record, id: id, label: body)
            switch kind {
            case "empty_mesh":
                issues.append(.init("geometry.emptyMesh", .blocker, area, id,
                                    "零件「\(body)」没有可导出的网格。", "Part \"\(body)\" has no exportable mesh.",
                                    target: bodyTarget))
            case "non_finite_vertices":
                issues.append(.init("geometry.nonFinite", .blocker, area, id,
                                    "零件「\(body)」包含无效坐标。", "Part \"\(body)\" contains non-finite coordinates.",
                                    target: bodyTarget))
            default:
                issues.append(.init("geometry.\(kind)", .blocker, area, id,
                                    "零件「\(body)」未通过几何检查（\(kind)）。", "Part \"\(body)\" failed geometry check (\(kind)).",
                                    target: bodyTarget))
            }
        }
        if check["complete"] as? Bool == false {
            issues.append(.init("geometry.issueBudget", .blocker, area, nil,
                                "几何问题较多，请先修复已列出的特征或零件后重新检查。",
                                "Many geometry issues found. Fix the listed features or parts and check again.",
                                target: target(.project, record: record)))
        }

        let bodyRows = (check["model"] as? [String: Any])?["bodies"] as? [[String: Any]] ?? []
        let sketches = try sketchSummaries(document)
        if summary.sketchCount > sketches.count {
            issues.append(.init("sketch.budget", .blocker, area, nil,
                                "草图数量超出交付检查上限，请拆分工程后再导出。",
                                "The sketch count exceeds the delivery inspection limit. Split the project before exporting.",
                                target: target(.project, record: record)))
        }

        if record.kind == .cad3D {
            if summary.bodyCount == 0 {
                issues.append(.init("geometry.noSolids", .blocker, area, nil,
                                    "请先完成三维实体建模，再导出 STL。", "Finish 3D solid modeling before exporting STL.",
                                    target: target(.project, record: record)))
            }
            for body in bodyRows where body["openSurfaceBRep"] as? Bool == true && body["analyticBRep"] as? Bool != true {
                let name = body["name"] as? String ?? ""
                let bodyID = uuid(body["id"])
                issues.append(.init("geometry.openSurface", .blocker, area, bodyID,
                                    "零件「\(name)」是开放曲面而非封闭实体，无法导出 STL。",
                                    "Part \"\(name)\" is an open surface, not a closed solid, and cannot be exported as STL.",
                                    target: target(.part, record: record, id: bodyID, label: name)))
            }
            if summary.bodyCount > 0 {
                issues.append(contentsOf: stlPreflight(document, record: record))
            }
            issues.append(contentsOf: inspectFeatures(document, record: record, sketches: sketches))
            if summary.hasAssembly {
                issues.append(contentsOf: try await inspectAssembly(document, record: record))
            }
        }

        issues.append(contentsOf: try inspectSketches(document, record: record, sketches: sketches))
        if summary.drawingPageCount > 0 {
            issues.append(contentsOf: inspectDrawings(document, record: record))
        }
        return issues
    }

    private static func stlPreflight(_ document: FloeCADDocument, record: PersonalContentRecord) -> [StudioDeliveryFinding] {
        let excluded: [CADExchangeCoverageItem]
        switch document.nativePartExport(format: "stl", pageID: nil, acceptPartial: false,
                                         expectedChangeCount: document.exchangeChangeCount) {
        case .success(_, _, let coverage):
            if coverage.complete && coverage.excludedCount == 0 && coverage.includedCount > 0 { return [] }
            excluded = coverage.excludedItems
        case .coverageRequired(let coverage):
            excluded = coverage.excludedItems
        case .failure(let error):
            return [.init("geometry.export", .blocker, "cad", nil,
                          "STL 导出检查未通过：\(error.message)", "STL export check failed: \(error.message)",
                          target: target(.project, record: record))]
        case .coverage:
            return [.init("geometry.export", .blocker, "cad", nil,
                          "STL 导出检查未返回完整结果。", "STL export check did not return a complete result.",
                          target: target(.project, record: record))]
        }
        if excluded.isEmpty {
            return [.init("geometry.export", .blocker, "cad", nil,
                          "没有可完整导出的 STL 实体。", "No solid can be exported completely to STL.",
                          target: target(.project, record: record))]
        }
        return excluded.prefix(8).map { item in
            .init("geometry.excluded", .blocker, "cad", item.bodyID,
                  "零件「\(item.name)」无法完整导出 STL：\(item.reason ?? "不支持")",
                  "Part \"\(item.name)\" cannot be fully exported to STL: \(item.reason ?? "unsupported")",
                  target: target(.part, record: record, id: item.bodyID, label: item.name))
        }
    }

    private static func inspectFeatures(_ document: FloeCADDocument, record: PersonalContentRecord,
                                        sketches: [SketchSummary]) -> [StudioDeliveryFinding] {
        let known = Set(sketches.map(\.id))
        let reply = CADParameterService(document: document).handle(action: "list", args: [:])
        guard reply["ok"] as? Bool == true, let features = reply["features"] as? [[String: Any]] else {
            return [.init("feature.unreadable", .blocker, "cad", nil,
                          "无法读取特征历史，请打开工程检查。", "The feature history could not be read. Open the project to check it.",
                          target: target(.project, record: record))]
        }
        guard features.count <= 4_096 else {
            return [.init("feature.budget", .blocker, "cad", nil,
                          "特征数量超出交付检查上限，请拆分工程后再导出。",
                          "The feature count exceeds the delivery inspection limit. Split the project before exporting.",
                          target: target(.project, record: record))]
        }
        var issues: [StudioDeliveryFinding] = []
        for feature in features where feature["suppressed"] as? Bool != true {
            let id = uuid(feature["id"])
            let name = feature["name"] as? String ?? ""
            let dependencies = feature["dependencies"] as? [String: Any]
            let refs = dependencies?["sketch_ids"] as? [String] ?? []
            if refs.contains(where: { uuid($0).map { !known.contains($0) } ?? true }) {
                issues.append(.init("feature.missingSketch", .blocker, "cad", id,
                                    "特征「\(name)」引用的草图已缺失或无效。",
                                    "Feature \"\(name)\" references a missing or invalid sketch.",
                                    target: target(.feature, record: record, id: id, label: name)))
            }
        }
        return issues
    }

    private static func inspectAssembly(_ document: FloeCADDocument, record: PersonalContentRecord) async throws -> [StudioDeliveryFinding] {
        let service = CADAssemblyService(document: document)
        let report = service.handle(action: "report", args: [:])
        guard report["ok"] as? Bool == true else {
            return [.init("assembly.invalid", .blocker, "cad", nil,
                          "装配资料未能通过检查：\(report["message"] as? String ?? "invalid")",
                          "The assembly failed inspection: \(report["message"] as? String ?? "invalid")",
                          target: target(.project, record: record))]
        }
        try Task.checkCancellation()
        var issues: [StudioDeliveryFinding] = []
        let instanceNames = Dictionary(uniqueKeysWithValues: (report["instances"] as? [[String: Any]] ?? []).compactMap { row -> (UUID, String)? in
            guard let id = uuid(row["id"]) else { return nil }
            return (id, row["name"] as? String ?? id.uuidString)
        })
        func firstUUID(_ keys: [String]) -> UUID? {
            for key in keys {
                if let raw = (report[key] as? [String])?.first, let id = UUID(uuidString: raw) { return id }
            }
            return nil
        }
        let conflicts = Set((report["conflicting"] as? [String] ?? []) + (report["conflicts"] as? [String] ?? []))
        if !conflicts.isEmpty {
            let id = firstUUID(["conflicting", "conflicts"])
            issues.append(.init("assembly.conflict", .blocker, "cad", id,
                                "\(conflicts.count) 个装配约束相互冲突，请调整后再导出。",
                                "\(conflicts.count) assembly constraint(s) conflict. Resolve them before exporting.",
                                target: target(id != nil ? .assemblyInstance : .project, record: record, id: id,
                                               label: id.flatMap { instanceNames[$0] })))
        }
        let invalidCount = ["invalidRefs", "invalidNestedRefs", "nestedInvalidRefs"]
            .reduce(0) { $0 + ((report[$1] as? [String])?.count ?? 0) }
        if invalidCount > 0 {
            let id = firstUUID(["invalidRefs", "invalidNestedRefs", "nestedInvalidRefs"])
            issues.append(.init("assembly.invalidReference", .blocker, "cad", id,
                                "\(invalidCount) 个装配约束引用了不存在的零件或几何。",
                                "\(invalidCount) assembly constraint(s) reference missing parts or geometry.",
                                target: target(id != nil ? .assemblyInstance : .project, record: record, id: id,
                                               label: id.flatMap { instanceNames[$0] })))
        }
        if let integrity = report["integrity"] as? [[String: Any]], !integrity.isEmpty {
            let detail = integrity.first?["message"] as? String ?? ""
            let id = uuid(integrity.first?["instanceID"] ?? integrity.first?["id"])
            issues.append(.init("assembly.integrity", .blocker, "cad", id,
                                "装配结构不完整：\(detail)", "The assembly structure is incomplete: \(detail)",
                                target: target(id != nil ? .assemblyInstance : .project, record: record, id: id)))
        }
        if report["solved"] as? Bool == false, conflicts.isEmpty, invalidCount == 0 {
            issues.append(.init("assembly.unsolved", .blocker, "cad", nil,
                                "装配约束未能求解，请检查装配关系。", "Assembly constraints could not be solved. Check the mates.",
                                target: target(.project, record: record)))
        }
        if report["dofCredible"] as? Bool == false {
            issues.append(.init("assembly.unreliableDOF", .blocker, "cad", nil,
                                "装配自由度分析未收敛，无法确认装配状态。",
                                "Assembly DOF analysis did not converge; assembly state cannot be verified.",
                                target: target(.project, record: record)))
        }
        if let stale = report["staleInstances"] as? [String], !stale.isEmpty {
            let id = stale.first.flatMap(UUID.init(uuidString:))
            issues.append(.init("assembly.stalePart", .warning, "cad", id,
                                "\(stale.count) 个装配实例的源零件版本较旧，请核对。",
                                "\(stale.count) assembly instance(s) reference an older part revision. Please review.",
                                target: target(.assemblyInstance, record: record, id: id, label: id.flatMap { instanceNames[$0] })))
        }
        if let redundant = report["redundantConstraints"] as? [String], !redundant.isEmpty {
            let id = redundant.first.flatMap(UUID.init(uuidString:))
            issues.append(.init("assembly.redundant", .warning, "cad", id,
                                "\(redundant.count) 个装配约束冗余。", "\(redundant.count) redundant assembly constraint(s).",
                                target: target(id != nil ? .assemblyInstance : .project, record: record, id: id)))
        }

        let references = service.handle(action: "references", args: [:])
        if references["ok"] as? Bool == true {
            if let missing = references["missingCount"] as? Int, missing > 0 {
                let refID = (references["references"] as? [[String: Any]])?.first { $0["missing"] as? Bool == true }
                    .flatMap { uuid($0["id"] ?? $0["referenceID"]) }
                issues.append(.init("assembly.missingReference", .blocker, "cad", refID,
                                    "\(missing) 个外部零件引用缺失，请重新关联或移除。",
                                    "\(missing) external part reference(s) are missing. Re-link or remove them.",
                                    target: target(.project, record: record, id: refID)))
            }
            if let updates = references["updateAvailableCount"] as? Int, updates > 0 {
                issues.append(.init("assembly.referenceUpdate", .warning, "cad", nil,
                                    "\(updates) 个外部零件有可用更新，请在装配面板确认后同步。",
                                    "\(updates) external part(s) have updates available. Confirm in the Assembly panel to update.",
                                    target: target(.project, record: record)))
            }
        }

        let plan = service.handle(action: "interferencePlan", args: [:])
        let pairs = plan["pairCount"] as? Int ?? 0
        if plan["ok"] as? Bool == true, pairs > 0 {
            if pairs > 496 {
                issues.append(.init("assembly.interferenceSkipped", .warning, "cad", nil,
                                    "装配零件较多，请在装配面板中运行完整干涉检查。",
                                    "Large assembly: run the full interference check in the Assembly panel.",
                                    target: target(.project, record: record)))
            } else {
                try Task.checkCancellation()
                let check = await service.handleAsync(action: "interference", args: [:])
                try Task.checkCancellation()
                if check["ok"] as? Bool == true {
                    let overlaps = check["interferences"] as? [[String: Any]] ?? []
                    for row in overlaps.prefix(8) {
                        let a = uuid(row["a"]), b = uuid(row["b"])
                        let nameA = a.flatMap { instanceNames[$0] } ?? "A"
                        let nameB = b.flatMap { instanceNames[$0] } ?? "B"
                        let volume = (row["volumeMM3"] as? Double).map { String(format: "%.3f", $0) } ?? "?"
                        let pairIDs = [a, b].compactMap { $0 }
                        issues.append(.init("assembly.interference", .blocker, "cad", a,
                                            "装配干涉：\(nameA) 与 \(nameB) 重叠 \(volume) mm³。",
                                            "Assembly interference: \(nameA) and \(nameB) overlap by \(volume) mm³.",
                                            target: target(.assemblyInstance, record: record, id: a,
                                                           linkedIDs: pairIDs, label: "\(nameA) / \(nameB)")))
                    }
                    if overlaps.count > 8 {
                        issues.append(.init("assembly.interferenceMore", .blocker, "cad", nil,
                                            "另有 \(overlaps.count - 8) 处装配干涉，请在装配面板查看。",
                                            "\(overlaps.count - 8) more assembly interference(s); see the Assembly panel.",
                                            target: target(.project, record: record)))
                    }
                    if let unresolved = check["unresolvedPairCount"] as? Int, unresolved > 0 {
                        issues.append(.init("assembly.interferenceUnresolved", .warning, "cad", nil,
                                            "\(unresolved) 对零件未能完成精确干涉检查。",
                                            "\(unresolved) part pair(s) could not be checked for exact interference.",
                                            target: target(.project, record: record)))
                    }
                } else if check["error"] as? String != "cancelled", !Task.isCancelled {
                    issues.append(.init("assembly.interferenceUnavailable", .warning, "cad", nil,
                                        "精确干涉检查未完成：\(check["message"] as? String ?? "unavailable")",
                                        "Exact interference check did not complete: \(check["message"] as? String ?? "unavailable")",
                                        target: target(.project, record: record)))
                }
            }
        }
        return issues
    }

    private static func inspectDrawings(_ document: FloeCADDocument, record: PersonalContentRecord) -> [StudioDeliveryFinding] {
        let service = CADDrawingService(document: document)
        let reply = service.handle(action: "pages", args: [:])
        guard reply["ok"] as? Bool == true, let pages = reply["pages"] as? [[String: Any]] else {
            return [.init("drawing.invalid", .blocker, "cad", nil,
                          "图纸资料未能通过检查：\(reply["message"] as? String ?? "invalid")",
                          "The drawing set failed inspection: \(reply["message"] as? String ?? "invalid")",
                          target: target(.project, record: record))]
        }
        var issues: [StudioDeliveryFinding] = []
        for page in pages {
            let id = uuid(page["id"])
            let name = page["name"] as? String ?? ""
            let pageTarget = target(.drawingPage, record: record, id: id, label: name)
            if page["missingExplodedView"] as? Bool == true {
                issues.append(.init("drawing.missingExplodedView", .blocker, "cad", id,
                                    "图纸「\(name)」引用的爆炸图已删除。", "Drawing \"\(name)\" references a deleted exploded view.",
                                    target: pageTarget))
            }
            if page["sectionIncomplete"] as? Bool == true {
                issues.append(.init("drawing.sectionIncomplete", .blocker, "cad", id,
                                    "图纸「\(name)」的剖视不完整，无法导出。", "Drawing \"\(name)\" has an incomplete section and cannot be exported.",
                                    target: pageTarget))
            }
            if let missing = page["missingBodyIDs"] as? [String], !missing.isEmpty {
                issues.append(.init("drawing.missingBody", .blocker, "cad", id,
                                    "图纸「\(name)」引用的零件已不存在。", "Drawing \"\(name)\" references missing parts.",
                                    target: pageTarget))
            }
            if let missingInstances = page["missingInstanceIDs"] as? [String], !missingInstances.isEmpty {
                issues.append(.init("drawing.missingInstance", .blocker, "cad", id,
                                    "图纸「\(name)」引用的 \(missingInstances.count) 个装配实例已不存在。",
                                    "Drawing \"\(name)\" references \(missingInstances.count) missing assembly instance(s).",
                                    target: pageTarget))
            }
            if let count = page["bindingIssueCount"] as? Int, count > 0 {
                let firstDetail = (page["bindingIssues"] as? [String])?.first
                let suffixZH = firstDetail.map { "：\($0)" } ?? ""
                let suffixEN = firstDetail.map { ": \($0)" } ?? ""
                issues.append(.init("drawing.binding", .blocker, "cad", id,
                                    "图纸「\(name)」有 \(count) 处视图或标注关联失效\(suffixZH)",
                                    "Drawing \"\(name)\" has \(count) broken view or annotation association(s)\(suffixEN)",
                                    target: pageTarget))
            }
            if page["bomVectorComplete"] as? Bool == false {
                issues.append(.init("drawing.bomIncomplete", .blocker, "cad", id,
                                    "图纸「\(name)」的 BOM 表超出图纸容量，无法完整矢量导出。",
                                    "Drawing \"\(name)\" BOM exceeds sheet capacity and cannot be exported completely.",
                                    target: pageTarget))
            }
            if page["stale"] as? Bool == true {
                issues.append(.init("drawing.stale", .warning, "cad", id,
                                    "图纸「\(name)」基于旧版模型，导出将按当前模型投影。",
                                    "Drawing \"\(name)\" was pinned to an older model revision; export projects current geometry.",
                                    target: pageTarget))
            }
            if let pageID = id {
                let dimensions = service.handle(action: "dimensions", args: ["pageID": pageID.uuidString])
                if let bindingIssues = dimensions["dimensionBindingIssues"] as? [[String: Any]], !bindingIssues.isEmpty {
                    issues.append(.init("drawing.dimensionBinding", .blocker, "cad", pageID,
                                        "图纸「\(name)」有 \(bindingIssues.count) 处尺寸关联失效，请重新标注。",
                                        "Drawing \"\(name)\" has \(bindingIssues.count) broken dimension association(s). Re-dimension it.",
                                        target: pageTarget))
                }
                let staleAnnotations = (dimensions["manufacturingAnnotations"] as? [[String: Any]] ?? []).filter {
                    $0["stale"] as? Bool == true || $0["invalid"] as? Bool == true || $0["dangling"] as? Bool == true
                }
                if !staleAnnotations.isEmpty {
                    issues.append(.init("drawing.manufacturingAnnotation", .blocker, "cad", pageID,
                                        "图纸「\(name)」有 \(staleAnnotations.count) 处制造标注已失效或悬空，请核对。",
                                        "Drawing \"\(name)\" has \(staleAnnotations.count) stale or dangling manufacturing annotation(s).",
                                        target: pageTarget))
                }
            }
        }
        return issues
    }

    private static func inspectSketches(_ document: FloeCADDocument, record: PersonalContentRecord,
                                        sketches: [SketchSummary]) throws -> [StudioDeliveryFinding] {
        var issues: [StudioDeliveryFinding] = []
        if record.kind == .cad2D && !sketches.contains(where: { $0.entityCount > 0 }) {
            issues.append(.init("sketch.missing", .blocker, "cad", nil,
                                "请先创建二维草图，再导出 DXF。", "Create a 2D sketch before exporting DXF.",
                                target: target(.project, record: record)))
        }
        for sketch in sketches {
            let name = sketch.name
            let sketchTarget = target(.sketch, record: record, id: sketch.id, label: name)
            if record.kind == .cad2D && sketch.entityCount == 0 {
                issues.append(.init("sketch.empty", .warning, "cad", sketch.id,
                                    "草图「\(name)」为空，没有可导出的图元。", "Sketch \"\(name)\" is empty and has no geometry to export.",
                                    target: sketchTarget))
            }
            if sketch.row["support_status"] as? String == "error" {
                let detail = sketch.row["support_error"] as? String ?? ""
                issues.append(.init("sketch.support", .blocker, "cad", sketch.id,
                                    "草图「\(name)」的附着平面已失效：\(detail)", "Sketch \"\(name)\" support plane is broken: \(detail)",
                                    target: sketchTarget))
            }
            if let broken = sketch.row["externalBroken"] as? Int, broken > 0 {
                issues.append(.init("sketch.brokenExternalReference", .blocker, "cad", sketch.id,
                                    "草图「\(name)」有 \(broken) 条外部投影边已失效，请更新或断开投影。",
                                    "Sketch \"\(name)\" has \(broken) broken projected edge(s). Update or detach them.",
                                    target: sketchTarget))
            }
            if sketch.entityCount > 0 {
                issues.append(contentsOf: try inspectSketchEntities(document, record: record, sketch: sketch))
            }
            issues.append(contentsOf: try inspectSketchConstraints(document, record: record, sketch: sketch))

            if record.kind == .cad2D && sketch.entityCount > 0 {
                switch document.nativeSketchDXFData(sketchID: sketch.id) {
                case .success(let data, _):
                    do {
                        let report = try StudioDXFReadback.verify(data)
                        let expectation = try sketchDXFExpectation(document, sketch: sketch)
                        if !expectation.matches(report) {
                            issues.append(.init("dxf.readback", .blocker, "cad", sketch.id,
                                                "草图「\(name)」的 DXF 回读图元与源草图不一致。",
                                                "Sketch \"\(name)\" DXF read-back entities do not match the source sketch.",
                                                target: sketchTarget))
                        }
                    } catch {
                        issues.append(.init("dxf.readback", .blocker, "cad", sketch.id,
                                            "草图「\(name)」的 DXF 回读校验未通过：\(error.localizedDescription)",
                                            "Sketch \"\(name)\" DXF read-back failed: \(error.localizedDescription)",
                                            target: sketchTarget))
                    }
                case .failure(let error):
                    issues.append(.init("dxf.export", .blocker, "cad", sketch.id,
                                        "草图「\(name)」无法导出 DXF：\(error.message)",
                                        "Sketch \"\(name)\" cannot be exported to DXF: \(error.message)",
                                        target: sketchTarget))
                }
            }
        }
        return issues
    }

    private static func inspectSketchEntities(_ document: FloeCADDocument, record: PersonalContentRecord,
                                              sketch: SketchSummary) throws -> [StudioDeliveryFinding] {
        var issues: [StudioDeliveryFinding] = []
        var offset = 0
        while offset < sketch.entityCount {
            try Task.checkCancellation()
            let reply = document.nativeQueryJSON([
                "scope": "sketches", "sketchID": sketch.id.uuidString, "sketchOffset": 0, "sketchLimit": 1,
                "entityOffset": offset, "entityLimit": 512,
            ])
            guard reply.isOK,
                  let object = try JSONSerialization.jsonObject(with: reply.payload) as? [String: Any],
                  let row = (object["rows"] as? [[String: Any]])?.first else {
                return [.init("sketch.unreadable", .blocker, "cad", sketch.id,
                              "无法读取草图「\(sketch.name)」的图元。", "Sketch \"\(sketch.name)\" entities could not be read.",
                              target: target(.sketch, record: record, id: sketch.id, label: sketch.name))]
            }
            let rows = row["entityRows"] as? [[String: Any]] ?? []
            for entity in rows {
                let entityID = uuid(entity["id"]) ?? sketch.id
                let entityTarget = target(.sketchEntity, record: record, id: entityID,
                                          containerID: sketch.id, label: sketch.name)
                if entity["external_status"] as? String == "broken" {
                    let detail = entity["external_error"] as? String ?? ""
                    issues.append(.init("sketch.brokenExternalReference", .blocker, "cad", entityID,
                                        "草图「\(sketch.name)」的投影边已失效：\(detail)",
                                        "A projected edge in sketch \"\(sketch.name)\" is broken: \(detail)",
                                        target: entityTarget))
                }
                let entityKind = entity["kind"] as? String ?? ""
                if entityKind == "line", (entity["lengthMM"] as? Double ?? 0) <= 1e-9 {
                    issues.append(.init("sketch.degenerate", .blocker, "cad", entityID,
                                        "草图「\(sketch.name)」包含零长度直线，请删除或调整。",
                                        "Sketch \"\(sketch.name)\" contains a zero-length line. Delete or adjust it.",
                                        target: entityTarget))
                } else if ["circle", "arc", "polygon"].contains(entityKind), (entity["radius"] as? Double ?? 0) <= 1e-9 {
                    issues.append(.init("sketch.degenerate", .blocker, "cad", entityID,
                                        "草图「\(sketch.name)」包含非正半径图元，请调整。",
                                        "Sketch \"\(sketch.name)\" contains a non-positive radius entity. Adjust it.",
                                        target: entityTarget))
                } else if entityKind == "rect", (entity["widthMM"] as? Double ?? 0) <= 1e-9 || (entity["heightMM"] as? Double ?? 0) <= 1e-9 {
                    issues.append(.init("sketch.degenerate", .blocker, "cad", entityID,
                                        "草图「\(sketch.name)」包含零面积矩形，请调整。",
                                        "Sketch \"\(sketch.name)\" contains a zero-area rectangle. Adjust it.",
                                        target: entityTarget))
                } else if entityKind == "ellipse", (entity["radiusX"] as? Double ?? 0) <= 1e-9 || (entity["radiusY"] as? Double ?? 0) <= 1e-9 {
                    issues.append(.init("sketch.degenerate", .blocker, "cad", entityID,
                                        "草图「\(sketch.name)」包含退化椭圆，请调整。",
                                        "Sketch \"\(sketch.name)\" contains a degenerate ellipse. Adjust it.",
                                        target: entityTarget))
                } else if entityKind == "spline", (entity["points"] as? [[Double]] ?? []).count < 2 {
                    issues.append(.init("sketch.degenerate", .blocker, "cad", entityID,
                                        "草图「\(sketch.name)」的样条曲线至少需要两个拟合点。",
                                        "A spline in sketch \"\(sketch.name)\" needs at least two fit points.",
                                        target: entityTarget))
                }
            }
            guard let next = row["nextEntityOffset"] as? Int, !rows.isEmpty else { break }
            offset = next
            if offset > 40_000 {
                issues.append(.init("sketch.budget", .blocker, "cad", sketch.id,
                                    "草图「\(sketch.name)」图元数量超出交付检查上限。",
                                    "Sketch \"\(sketch.name)\" exceeds the delivery entity inspection limit.",
                                    target: target(.sketch, record: record, id: sketch.id, label: sketch.name)))
                break
            }
        }
        return issues
    }

    private static func inspectSketchConstraints(_ document: FloeCADDocument, record: PersonalContentRecord,
                                                 sketch: SketchSummary) throws -> [StudioDeliveryFinding] {
        var issues: [StudioDeliveryFinding] = []
        var offset = 0
        var reportedStates = Set<String>()
        while true {
            try Task.checkCancellation()
            let reply = document.nativeQueryJSON([
                "scope": "constraints", "sketchID": sketch.id.uuidString, "offset": offset, "limit": 500,
            ])
            guard reply.isOK, let object = try JSONSerialization.jsonObject(with: reply.payload) as? [String: Any] else {
                return [.init("sketch.constraintsUnreadable", .blocker, "cad", sketch.id,
                              "无法读取草图「\(sketch.name)」的约束与尺寸。", "Sketch \"\(sketch.name)\" constraints could not be read.",
                              target: target(.sketch, record: record, id: sketch.id, label: sketch.name))]
            }
            let rows = object["rows"] as? [[String: Any]] ?? []
            for row in rows where row["isDimension"] as? Bool == true {
                if row["kind"] as? String != "angle", let value = row["display_value"] as? Double, value <= 0 {
                    let dimensionID = uuid(row["id"]) ?? sketch.id
                    issues.append(.init("dimension.invalid", .blocker, "cad", dimensionID,
                                        "草图「\(sketch.name)」存在非正驱动尺寸，请调整为正值。",
                                        "Sketch \"\(sketch.name)\" has a non-positive driving dimension. Set a positive value.",
                                        target: target(.sketchEntity, record: record, id: dimensionID,
                                                       containerID: sketch.id, label: sketch.name)))
                }
            }
            if let state = rows.first?["sketch_solver_state"] as? String {
                let blamed = rows.first { $0["relation_state"] as? String == "conflicting" }
                let blamedID = blamed.flatMap { uuid($0["id"]) }
                let constraintTarget = target(blamedID != nil ? .sketchEntity : .sketch, record: record,
                                              id: blamedID ?? sketch.id, containerID: sketch.id, label: sketch.name)
                switch state {
                case "conflicting" where reportedStates.insert("conflicting").inserted:
                    issues.append(.init("sketch.conflicting", .blocker, "cad", blamedID ?? sketch.id,
                                        "草图「\(sketch.name)」的约束或驱动尺寸相互冲突，请调整后再导出。",
                                        "Sketch \"\(sketch.name)\" has conflicting constraints or driving dimensions. Resolve them before exporting.",
                                        target: constraintTarget))
                case "nonconverged" where reportedStates.insert("nonconverged").inserted:
                    issues.append(.init("sketch.nonconverged", .blocker, "cad", sketch.id,
                                        "草图「\(sketch.name)」的约束求解未收敛，请检查约束。",
                                        "Sketch \"\(sketch.name)\" constraint solving did not converge. Check its constraints.",
                                        target: target(.sketch, record: record, id: sketch.id, label: sketch.name)))
                case "unsupported" where reportedStates.insert("unsupported").inserted:
                    issues.append(.init("sketch.unsupported", .warning, "cad", sketch.id,
                                        "草图「\(sketch.name)」含当前版本不支持的约束关系，请核对。",
                                        "Sketch \"\(sketch.name)\" has constraint relations unsupported by this version. Please review.",
                                        target: target(.sketch, record: record, id: sketch.id, label: sketch.name)))
                default:
                    break
                }
            }
            if object["complete"] as? Bool ?? true { break }
            guard let next = object["nextOffset"] as? Int, next > offset, !rows.isEmpty else { break }
            offset = next
            if offset >= 10_000 {
                issues.append(.init("sketch.budget", .blocker, "cad", sketch.id,
                                    "草图「\(sketch.name)」约束数量超出交付检查上限。",
                                    "Sketch \"\(sketch.name)\" exceeds the delivery constraint inspection limit.",
                                    target: target(.sketch, record: record, id: sketch.id, label: sketch.name)))
                break
            }
        }
        return issues
    }

    // MARK: - CAM read-only inspection

    private static func inspectCAM(document: FloeCADDocument, record: PersonalContentRecord,
                                   directory: URL) async throws -> [StudioDeliveryFinding] {
        let area = "cam"
        if document.isClosed {
            return [.init("closed", .blocker, area, nil, "工程已关闭，请重新打开。", "The project is closed. Reopen it.",
                          target: target(.project, record: record))]
        }
        var issues: [StudioDeliveryFinding] = []
        if document.hasUnsavedChanges {
            issues.append(.init("unsavedChanges", .blocker, area, nil,
                                "工程有未保存的修改，请先保存后再导出。", "The project has unsaved edits. Save it before exporting.",
                                target: target(.project, record: record)))
        }
        let manufacturing = directory.appendingPathComponent("Manufacturing", isDirectory: true)
        let model: ManufacturingModel?
        do {
            model = try ManufacturingSessions.readExistingCAD(document: document, directory: manufacturing, ownerID: record.id)
        } catch {
            return issues + [.init("cam.unreadable", .blocker, area, nil,
                                   "加工资料未能通过校验：\(error.localizedDescription)",
                                   "Machining data failed validation: \(error.localizedDescription)",
                                   target: target(.project, record: record))]
        }
        guard let model else {
            return issues + [.init("cam.missing", .blocker, area, nil,
                                   "请先在 CAD → 加工中准备切削工序。", "Prepare machining operations in CAD → Manufacture first.",
                                   target: target(.project, record: record))]
        }
        if model.isBusy {
            return issues + [.init("cam.busy", .blocker, area, nil,
                                   "刀路正在计算，请等待完成或先取消。", "Toolpaths are still calculating. Wait for completion or cancel first.",
                                   target: target(.project, record: record))]
        }
        if !model.diagnostic.isEmpty {
            issues.append(.init("cam.diagnostic", .blocker, area, nil,
                                "加工服务报告问题：\(model.diagnostic)", "The machining service reported an issue: \(model.diagnostic)",
                                target: target(.project, record: record)))
        }
        var sourceCurrent = true
        do {
            try await ManufacturingSessions.validateCADSource(document: document, model: model, ownerID: record.id)
        } catch {
            sourceCurrent = false
            issues.append(.init("cam.sourceChanged", .blocker, area, nil,
                                "CAD 模型已更改，请在 CAD → 加工中确认同步几何并重新生成刀路。",
                                "The CAD model changed. Confirm the geometry update in CAD → Manufacture and regenerate toolpaths.",
                                target: target(.stock, record: record)))
        }
        do {
            try model.study.validate(requireOperations: true)
        } catch {
            issues.append(.init("cam.invalidStudy", .blocker, area, nil,
                                "工序设置不完整或无效：\(error.localizedDescription)",
                                "The operation setup is incomplete or invalid: \(error.localizedDescription)",
                                target: target(.project, record: record)))
        }
        let review = try model.camReviewReport(baseline: model.deliveryBaseline)
        let staticErrors = review.validity.findings.contains { $0.severity == .error && $0.code != "staleArtifact" }
        let canRecalculate = sourceCurrent && !model.requiresSourceUpdate && !staticErrors
        for finding in review.validity.findings {
            let severity: StudioDeliveryFinding.Severity
            switch finding.severity {
            case .error: severity = .blocker
            case .warning: severity = .warning
            case .info: continue
            }
            let prefix = finding.operationName.map { $0 + " · " } ?? ""
            let repair = finding.code == "staleArtifact" && canRecalculate ? "calculate" : nil
            let toolID = finding.toolID
            let findingTarget: StudioDeliveryTarget
            if let operationID = finding.operationID {
                findingTarget = StudioDeliveryTarget(kind: .operation, projectID: record.id,
                    id: UUID(uuidString: operationID), key: operationID, label: finding.operationName,
                    surface: "manufacturing")
            } else if let toolID {
                findingTarget = StudioDeliveryTarget(kind: .tool, projectID: record.id,
                    id: UUID(uuidString: toolID), key: toolID, surface: "manufacturing")
            } else {
                findingTarget = target(.project, record: record)
            }
            issues.append(.init("cam." + finding.code, severity, area,
                                finding.operationID.flatMap { UUID(uuidString: $0) },
                                prefix + finding.messageZH, prefix + finding.messageEN,
                                repair: repair, target: findingTarget))
        }
        if model.artifact == nil, canRecalculate {
            let firstOperation = model.study.cam?.enabledOperations.first
            let calculationTarget = firstOperation.map {
                StudioDeliveryTarget(kind: .operation, projectID: record.id, id: UUID(uuidString: $0.id),
                                     key: $0.id, label: $0.name, surface: "manufacturing")
            } ?? target(.project, record: record)
            issues.append(.init("cam.notCalculated", .blocker, area, nil,
                                "当前工序尚未生成有效刀路，请重新计算。",
                                "The current operations have no valid toolpaths yet. Recalculate.",
                                repair: "calculate", target: calculationTarget))
        }
        if let artifact = model.artifact, !supportsGenericNC(model.study, artifact),
           review.result?.isCurrent == true {
            issues.append(.init("cam.genericPostUnavailable", .warning, area, nil,
                                "当前刀路包含五轴或变刀轴运动，通用三轴 G-code 不适用；交付包仅含刀路数据与复核报告，请使用机床专用后处理。",
                                "The toolpath uses 5-axis or varying tool-axis motion, so generic 3-axis G-code does not apply. The package contains toolpath data and the review report; use your machine-specific post processor.",
                                target: target(.postSettings, record: record)))
        }
        if let postIssue = inspectPostOptions(in: manufacturing, record: record) {
            issues.append(postIssue)
        }
        return issues
    }

    // MARK: - Verified export into an empty private staging directory

    private static func exportCAD(document: FloeCADDocument, record: PersonalContentRecord,
                                  destination: URL, draft: Bool) async throws -> [URL] {
        var files: [URL] = []
        let prefix = draft ? "Draft-" : ""
        let changeCount = document.exchangeChangeCount
        if record.kind == .cad3D {
            var stagedSTL: (data: Data, triangles: Int)?
            switch document.nativePartExport(format: "stl", pageID: nil, acceptPartial: draft, expectedChangeCount: changeCount) {
            case .success(let bytes, _, let coverage):
                let triangles = coverage.items.filter(\.included).reduce(0) { $0 + $1.meshTriangleCount }
                if draft {
                    if triangles > 0 { stagedSTL = (bytes, triangles) }
                } else if coverage.complete, coverage.excludedCount == 0, coverage.includedCount > 0 {
                    stagedSTL = (bytes, triangles)
                } else {
                    throw PersonalContentError.changedDocument
                }
            case .coverageRequired, .coverage, .failure:
                if !draft { throw PersonalContentError.changedDocument }
            }
            if let stagedSTL {
                let url = destination.appendingPathComponent(prefix + "Model.stl")
                try writeStaged(stagedSTL.data, to: url, root: destination)
                let readBack = try PersonalPreviewFile(root: destination, url: url, maximumBytes: 256 * 1_024 * 1_024).data()
                let plan = try await CADMeshImportService.parseSingleMeshOffMain(
                    data: readBack, fileName: url.lastPathComponent, format: "stl", unitScale: 1,
                    cancellation: MeshImportCancellation())
                guard plan.triangleCount == stagedSTL.triangles else { throw PersonalContentError.changedDocument }
                files.append(url)
            }
        }

        if record.kind == .cad2D {
            let sketches = try sketchSummaries(document)
            var index = 0
            for sketch in sketches where sketch.entityCount > 0 {
                try Task.checkCancellation()
                index += 1
                guard case .success(let data, _) = document.nativeSketchDXFData(sketchID: sketch.id, readableDraft: draft) else {
                    if draft { continue }
                    throw PersonalContentError.changedDocument
                }
                let url = destination.appendingPathComponent("\(prefix)Sketch-\(index).dxf")
                if draft {
                    do {
                        let report = try StudioDXFReadback.verify(data, strict: false)
                        guard report.segmentCount > 0 else { continue }
                    } catch { continue }
                }
                try writeStaged(data, to: url, root: destination)
                let readBack = try PersonalPreviewFile(root: destination, url: url, maximumBytes: 32 * 1_024 * 1_024).data()
                let report = try StudioDXFReadback.verify(readBack, strict: !draft)
                let expectation = try sketchDXFExpectation(document, sketch: sketch)
                guard expectation.matches(report, strict: !draft) else {
                    if draft { continue }
                    throw PersonalContentError.changedDocument
                }
                files.append(url)
            }
        }

        let pages = drawingPageIDs(document)
        for (index, pageID) in pages.enumerated() {
            try Task.checkCancellation()
            guard case .success(let data, _) = await document.nativeExportDataAsync(format: "dxf", pageID: pageID) else {
                if draft { continue }
                throw PersonalContentError.changedDocument
            }
            if draft {
                do { _ = try StudioDXFReadback.verify(data, strict: false) } catch { continue }
            }
            let url = destination.appendingPathComponent("\(prefix)Drawing-\(index + 1).dxf")
            try writeStaged(data, to: url, root: destination)
            let readBack = try PersonalPreviewFile(root: destination, url: url, maximumBytes: 32 * 1_024 * 1_024).data()
            _ = try StudioDXFReadback.verify(readBack, strict: !draft)
            files.append(url)
        }
        return files
    }

    private static func exportCAM(document: FloeCADDocument, record: PersonalContentRecord,
                                  directory: URL, destination: URL, draft: Bool) async throws -> [URL] {
        let manufacturing = directory.appendingPathComponent("Manufacturing", isDirectory: true)
        guard let model = try ManufacturingSessions.readExistingCAD(document: document, directory: manufacturing, ownerID: record.id),
              !model.isBusy else { throw PersonalFileActionError.busy }
        let lease = try model.storageLeaseProvider?()
        defer { withExtendedLifetime(lease) {} }
        if draft {
            try? await ManufacturingSessions.validateCADSource(document: document, model: model, ownerID: record.id)
        } else {
            try await ManufacturingSessions.validateCADSource(document: document, model: model, ownerID: record.id)
        }
        try Task.checkCancellation()
        let prefix = draft ? "Draft-" : ""
        let study = model.study
        let studyFingerprint = try study.fingerprint()
        let report = try model.camReviewReport(baseline: model.deliveryBaseline)
        guard report.studyFingerprint == studyFingerprint else { throw ManufacturingError.stale }

        // A toolpath is only exported alongside the report when BOTH belong to
        // the exact same study fingerprint — drafts never mix an older saved
        // toolpath with a newer edited/reordered study.
        let matchedArtifact: ManufacturingArtifact? = model.artifact.flatMap { candidate in
            guard candidate.studyID == study.id, candidate.startingStockSHA256 == nil,
                  candidate.inputSHA256 == studyFingerprint,
                  (try? candidate.result.validate(for: study)) != nil else { return nil }
            return candidate
        }
        if !draft {
            guard let matchedArtifact, report.result?.isCurrent == true, !report.validity.hasErrors else {
                throw ManufacturingError.stale
            }
        }

        let reportJSONURL = destination.appendingPathComponent(prefix + "CAM-Review.json")
        let reportMDURL = destination.appendingPathComponent(prefix + "CAM-Review.md")
        try writeStaged(try report.encoded(), to: reportJSONURL, root: destination)
        try writeStaged(Data(report.markdown(zh: prefersChineseCAM()).utf8), to: reportMDURL, root: destination)
        var files = [reportJSONURL, reportMDURL]
        var verifiedPair: (toolpath: URL, nc: URL?, artifact: ManufacturingArtifact)?

        if let artifact = matchedArtifact {
            let toolpath = destination.appendingPathComponent(prefix + "Toolpath.json")
            try writeStaged(try ManufacturingArchive.toolpath(artifact.result), to: toolpath, root: destination)
            var stagedNC: URL?
            files.append(toolpath)
            if supportsGenericNC(study, artifact), let options = try? loadPostOptions(in: manufacturing) {
                let output = try await Task.detached(priority: .userInitiated) {
                    try ManufacturingNCPost.generate(study: study, artifact: artifact, options: options)
                }.value
                try Task.checkCancellation()
                let nc = destination.appendingPathComponent(prefix + "Toolpath.nc")
                try writeStaged(Data(output.source.utf8), to: nc, root: destination)
                stagedNC = nc
                files.append(nc)
            }
            verifiedPair = (toolpath, stagedNC, artifact)
        }

        if let verifiedPair {
            let ncURL = verifiedPair.nc
            _ = try await personalPreviewOffMain {
                try verifyCAMStaging(root: destination, toolpathURL: verifiedPair.toolpath, reportJSONURL: reportJSONURL,
                                     reportMDURL: reportMDURL, ncURL: ncURL, artifact: verifiedPair.artifact,
                                     report: report, draft: draft)
            }
        } else {
            _ = try await personalPreviewOffMain {
                try verifyCAMReportStaging(root: destination, reportJSONURL: reportJSONURL,
                                           reportMDURL: reportMDURL, report: report)
            }
        }
        guard !model.isBusy, try model.study.fingerprint() == studyFingerprint else {
            throw ManufacturingError.stale
        }
        if !draft {
            guard model.artifact?.inputSHA256 == studyFingerprint else { throw ManufacturingError.stale }
            try await ManufacturingSessions.validateCADSource(document: document, model: model, ownerID: record.id)
        }
        return files
    }

    // MARK: - Storage and post settings helpers

    private static func prepareDestination(_ destination: URL, projectDirectory: URL) throws -> URL {
        guard destination.isFileURL, projectDirectory.isFileURL else { throw PersonalContentError.invalidProject }
        var info = stat()
        if lstat(destination.path, &info) == 0 {
            guard info.st_mode & S_IFMT != S_IFLNK else { throw PersonalContentError.invalidProject }
        } else {
            guard errno == ENOENT else { throw PersonalContentError.storageUnavailable }
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        }
        // Resolve ancestor aliases (such as /tmp) once; PersonalPreviewFile then
        // anchors every read beneath this exact canonical directory descriptor.
        let target = destination.standardizedFileURL.resolvingSymlinksInPath()
        let project = projectDirectory.standardizedFileURL.resolvingSymlinksInPath()
        guard target.path != project.path, !project.path.hasPrefix(target.path + "/"),
              lstat(target.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
            throw PersonalContentError.invalidProject
        }
        guard try FileManager.default.contentsOfDirectory(atPath: target.path).isEmpty else {
            throw FloeError.validationFailed(IDELanguageRunText.t(
                "导出暂存目录必须为空，不会覆盖已有文件。",
                "The export staging directory must be empty; existing files are never overwritten."))
        }
        return target
    }

    private static func writeStaged(_ data: Data, to url: URL, root: URL) throws {
        try Task.checkCancellation()
        guard !data.isEmpty, data.count <= 256 * 1_024 * 1_024,
              url.deletingLastPathComponent().standardizedFileURL.path == root.standardizedFileURL.path else {
            throw PersonalContentError.invalidProject
        }
        try data.write(to: url, options: .withoutOverwriting)
        let verified = try PersonalPreviewFile(root: root, url: url, maximumBytes: 256 * 1_024 * 1_024).data()
        guard verified == data else { throw PersonalContentError.changedDocument }
    }

    private nonisolated static func loadPostOptions(in manufacturing: URL) throws -> ManufacturingNCOptions {
        let settings = manufacturing.appendingPathComponent("nc/post-options.json")
        guard FileManager.default.fileExists(atPath: settings.path) else { return ManufacturingNCOptions() }
        let values = try settings.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              let size = values.fileSize, size > 0, size <= 32_768 else {
            throw ManufacturingError.invalid("post settings")
        }
        let options = try JSONDecoder().decode(ManufacturingNCOptions.self, from: Data(contentsOf: settings))
        try validatePostOptions(options)
        return options
    }

    private nonisolated static func validatePostOptions(_ options: ManufacturingNCOptions) throws {
        guard options.fallbackSpindleRPM.isFinite, (1...100_000).contains(options.fallbackSpindleRPM),
              options.connectionFeedMMPerMinute.isFinite, (0.000001...1_000_000).contains(options.connectionFeedMMPerMinute),
              options.extraClearanceMM.isFinite, (0...10_000).contains(options.extraClearanceMM),
              options.toolNumbers.count <= 256, options.toolNumbers.values.allSatisfy({ (1...9999).contains($0) }),
              Set(options.toolNumbers.values).count == options.toolNumbers.count else {
            throw ManufacturingError.invalid("post settings")
        }
    }

    private nonisolated static func postOptionsHash(in manufacturing: URL) throws -> String? {
        let settings = manufacturing.appendingPathComponent("nc/post-options.json")
        guard FileManager.default.fileExists(atPath: settings.path) else { return nil }
        return try PersonalPreviewFile(root: manufacturing, url: settings, maximumBytes: 32_768).sha256()
    }

    private static func inspectPostOptions(in manufacturing: URL, record: PersonalContentRecord) -> StudioDeliveryFinding? {
        let settings = manufacturing.appendingPathComponent("nc/post-options.json")
        guard FileManager.default.fileExists(atPath: settings.path) else { return nil }
        do { _ = try loadPostOptions(in: manufacturing); return nil }
        catch {
            return .init("cam.postSettings", .blocker, "cam", nil,
                         "已保存的刀路导出设置无效，请在加工工作台的“生成 G-code”中重新确认。",
                         "The saved toolpath export settings are invalid. Reconfirm them in Generate G-code.",
                         target: target(.postSettings, record: record))
        }
    }

    private nonisolated static func supportsGenericNC(_ study: ManufacturingStudy, _ artifact: ManufacturingArtifact) -> Bool {
        guard study.acMotion == nil else { return false }
        let paths = artifact.result.paths
        guard !paths.isEmpty else { return false }
        if paths.allSatisfy({ $0.kind.hasPrefix("turning-") }) { return true }
        guard paths.allSatisfy({ $0.kind.hasPrefix("cam-") }) else { return false }
        return paths.allSatisfy { path in
            path.joints == nil && (path.toolAxes?.allSatisfy {
                $0.count == 3 && abs($0[0]) < 1e-9 && abs($0[1]) < 1e-9 && abs($0[2] - 1) < 1e-9
            } ?? false)
        }
    }

    private nonisolated static func prefersChineseCAM() -> Bool {
        IDELanguageRunText.t("中文", "en") == "中文"
    }

    private nonisolated static func verifyCAMReportStaging(root: URL, reportJSONURL: URL,
                                                           reportMDURL: URL, report: CAMReviewReport) throws -> Bool {
        let jsonData = try PersonalPreviewFile(root: root, url: reportJSONURL, maximumBytes: 32_000_000).data()
        let decoded = try JSONDecoder().decode(CAMReviewReport.self, from: jsonData)
        guard decoded == report, decoded.studyFingerprint == report.studyFingerprint,
              decoded.reportDigest == ManufacturingStudy.digest(try decoded.payloadEncoded()) else {
            throw ManufacturingError.archive("Exported review report failed read-back")
        }
        let markdown = String(decoding: try PersonalPreviewFile(root: root, url: reportMDURL, maximumBytes: 4_000_000).data(), as: UTF8.self)
        guard markdown.contains(report.reportDigest), markdown.contains(report.studyFingerprint) else {
            throw ManufacturingError.archive("Markdown review report is not bound to the study revision")
        }
        return true
    }

    private nonisolated static func verifyCAMStaging(root: URL, toolpathURL: URL, reportJSONURL: URL,
                                                     reportMDURL: URL, ncURL: URL?, artifact: ManufacturingArtifact,
                                                     report: CAMReviewReport, draft: Bool) throws -> Bool {
        let pathsData = try PersonalPreviewFile(root: root, url: toolpathURL, maximumBytes: 64_000_000).data()
        let paths: [ManufacturingResult.Path]
        if let direct = try? JSONDecoder().decode([ManufacturingResult.Path].self, from: pathsData) {
            paths = direct
        } else {
            struct Timed: Decodable { let paths: [ManufacturingResult.Path] }
            paths = try JSONDecoder().decode(Timed.self, from: pathsData).paths
        }
        let expected = artifact.result.paths
        guard paths.count == expected.count,
              paths.map(\.operationID) == expected.map(\.operationID),
              paths.map(\.kind) == expected.map(\.kind),
              paths.map(\.points) == expected.map(\.points) else {
            throw ManufacturingError.archive("Exported toolpath does not match the reviewed result")
        }
        let expectedOperations = report.operations.filter(\.enabled).map(\.operationID)
        let actualOperations = paths.filter { $0.kind.hasPrefix("cam-") }.compactMap(\.operationID)
        var seen = Set<String>()
        var ordered: [String] = []
        for id in actualOperations where seen.insert(id).inserted { ordered.append(id) }
        if !expectedOperations.isEmpty {
            guard ordered == expectedOperations else {
                throw ManufacturingError.archive("Exported toolpath operation order differs from the review report")
            }
        }

        let jsonData = try PersonalPreviewFile(root: root, url: reportJSONURL, maximumBytes: 32_000_000).data()
        let decoded = try JSONDecoder().decode(CAMReviewReport.self, from: jsonData)
        guard decoded == report, decoded.studyFingerprint == artifact.inputSHA256,
              decoded.reportDigest == ManufacturingStudy.digest(try decoded.payloadEncoded()),
              draft || (decoded.result?.isCurrent == true && !decoded.validity.hasErrors) else {
            throw ManufacturingError.archive("Exported review report does not match the toolpath revision")
        }
        let markdown = String(decoding: try PersonalPreviewFile(root: root, url: reportMDURL, maximumBytes: 4_000_000).data(), as: UTF8.self)
        guard markdown.contains(report.reportDigest), markdown.contains(report.studyFingerprint) else {
            throw ManufacturingError.archive("Markdown review report is not bound to the exported revision")
        }
        if let ncURL {
            let text = String(decoding: try PersonalPreviewFile(root: root, url: ncURL, maximumBytes: 24_000_000).data(), as: UTF8.self)
            let program = try NCCodec.decode(text)
            let roundTrip = try NCVerification.roundTrip(program)
            guard roundTrip.passed, !program.motions.isEmpty else {
                throw ManufacturingError.archive("NC toolpath read-back failed")
            }
        }
        return true
    }

    // MARK: - Native read helpers and fingerprints

    private static func sketchSummaries(_ document: FloeCADDocument) throws -> [SketchSummary] {
        var result: [SketchSummary] = []
        var offset = 0
        while true {
            let reply = document.nativeQueryJSON([
                "scope": "sketches", "sketchOffset": offset, "sketchLimit": 50, "entityOffset": 0, "entityLimit": 1,
            ])
            guard reply.isOK, let object = try JSONSerialization.jsonObject(with: reply.payload) as? [String: Any] else {
                throw PersonalContentError.invalidProject
            }
            let rows = object["rows"] as? [[String: Any]] ?? []
            for row in rows {
                guard let id = uuid(row["id"]) else { throw PersonalContentError.invalidProject }
                result.append(SketchSummary(id: id, name: row["name"] as? String ?? "",
                                            entityCount: row["entities"] as? Int ?? 0, row: row))
            }
            if object["sketchesComplete"] as? Bool ?? true { break }
            guard let next = object["nextSketchOffset"] as? Int, next > offset, !rows.isEmpty else { break }
            offset = next
            if result.count >= 128 { break }
        }
        return result
    }

    private static func drawingPageIDs(_ document: FloeCADDocument) -> [UUID] {
        let reply = CADDrawingService(document: document).handle(action: "pages", args: [:])
        guard reply["ok"] as? Bool == true else { return [] }
        return (reply["pages"] as? [[String: Any]] ?? []).compactMap { uuid($0["id"]) }
    }

    private static func geometryToken(_ document: FloeCADDocument, kind: PersonalContentKind) -> String {
        if kind == .cad3D {
            switch document.nativePrintGeometrySnapshot(
                expectedRevision: document.revision, expectedChangeCount: document.exchangeChangeCount,
                expectedContentSHA256: document.contentSHA256) {
            case .success(let data, _, let coverage):
                return StudioToolOutput.hash(data) + ":\(coverage.includedCount):\(coverage.excludedCount)"
            case .failure(let error):
                return "unavailable:" + error.code
            case .coverageRequired(let coverage):
                return "partial:\(coverage.includedCount):\(coverage.excludedCount)"
            case .coverage(let coverage):
                return "coverage:\(coverage.includedCount):\(coverage.excludedCount)"
            }
        }
        let sketches = (try? sketchSummaries(document)) ?? []
        var rows: [[String: Any]] = []
        for sketch in sketches where sketch.entityCount > 0 {
            if case .success(let data, _) = document.nativeSketchDXFData(sketchID: sketch.id) {
                rows.append(["id": sketch.id.uuidString, "sha256": StudioToolOutput.hash(data)])
            } else {
                rows.append(["id": sketch.id.uuidString, "sha256": "unavailable"])
            }
        }
        return StudioToolOutput.hash((try? JSONSerialization.data(withJSONObject: rows, options: [.sortedKeys])) ?? Data())
    }

    private static func drawingToken(_ document: FloeCADDocument) -> String {
        guard document.summary().drawingPageCount > 0 else { return "none" }
        let reply = CADDrawingService(document: document).handle(action: "pages", args: [:])
        let rows = (reply["pages"] as? [[String: Any]] ?? []).map { page -> [String: Any] in
            [
                "id": page["id"] ?? "", "name": page["name"] ?? "",
                "stale": page["stale"] ?? false, "outputBlocked": page["outputBlocked"] ?? false,
                "sourceBodyIDs": page["sourceBodyIDs"] ?? [], "modelRevision": page["modelRevision"] ?? NSNull(),
                "explodedViewID": page["explodedViewID"] ?? NSNull(),
                "bindingIssueCount": page["bindingIssueCount"] ?? 0,
            ]
        }
        return StudioToolOutput.hash((try? JSONSerialization.data(withJSONObject: rows, options: [.sortedKeys])) ?? Data())
    }

    private static func uuid(_ value: Any?) -> UUID? {
        if let id = value as? UUID { return id }
        if let raw = value as? String { return UUID(uuidString: raw) }
        return nil
    }

    nonisolated struct RectBounds: Equatable, Sendable {
        var minX = Double.infinity, minY = Double.infinity
        var maxX = -Double.infinity, maxY = -Double.infinity
        mutating func include(_ x: Double, _ y: Double) {
            minX = min(minX, x); minY = min(minY, y)
            maxX = max(maxX, x); maxY = max(maxY, y)
        }
    }

    private struct DXFExpectation {
        var lines = 0, circles = 0, arcs = 0, polylines = 0, minSegments = 0
        var hasTessellatedCurve = false
        var bounds = RectBounds()

        func matches(_ report: StudioDXFReadback.Report, strict: Bool = true) -> Bool {
            guard strict else { return report.segmentCount > 0 }
            guard report.lineCount == lines, report.circleCount == circles,
                  report.arcCount == arcs, report.polylineCount == polylines,
                  report.segmentCount >= minSegments else { return false }
            let tolerance = 1e-5
            guard bounds.minX >= report.bounds.minX - tolerance && bounds.maxX <= report.bounds.maxX + tolerance
                    && bounds.minY >= report.bounds.minY - tolerance && bounds.maxY <= report.bounds.maxY + tolerance else {
                return false
            }
            if hasTessellatedCurve {
                // Interpolating splines/exact curves may legitimately overshoot
                // their fit-point hull slightly between control points.
                let margin = max(1.0, 0.5 * max(bounds.maxX - bounds.minX, bounds.maxY - bounds.minY))
                return report.bounds.minX >= bounds.minX - margin && report.bounds.maxX <= bounds.maxX + margin
                    && report.bounds.minY >= bounds.minY - margin && report.bounds.maxY <= bounds.maxY + margin
            }
            return report.bounds.minX >= bounds.minX - tolerance && report.bounds.maxX <= bounds.maxX + tolerance
                && report.bounds.minY >= bounds.minY - tolerance && report.bounds.maxY <= bounds.maxY + tolerance
        }
    }

    private static func sketchDXFExpectation(_ document: FloeCADDocument, sketch: SketchSummary) throws -> DXFExpectation {
        var expected = DXFExpectation()
        var offset = 0
        while offset < sketch.entityCount {
            let reply = document.nativeQueryJSON([
                "scope": "sketches", "sketchID": sketch.id.uuidString, "sketchOffset": 0, "sketchLimit": 1,
                "entityOffset": offset, "entityLimit": 512,
            ])
            guard reply.isOK, let object = try JSONSerialization.jsonObject(with: reply.payload) as? [String: Any],
                  let row = (object["rows"] as? [[String: Any]])?.first else { throw PersonalContentError.invalidProject }
            let entities = row["entityRows"] as? [[String: Any]] ?? []
            for entity in entities {
                func point(_ key: String) -> (Double, Double)? {
                    guard let pair = entity[key] as? [Double], pair.count == 2 else { return nil }
                    return (pair[0], pair[1])
                }
                switch entity["kind"] as? String ?? "" {
                case "line":
                    expected.lines += 1; expected.minSegments += 1
                    if let a = point("a") { expected.bounds.include(a.0, a.1) }
                    if let b = point("b") { expected.bounds.include(b.0, b.1) }
                case "circle":
                    expected.circles += 1
                    if let c = point("center"), let r = entity["radius"] as? Double {
                        expected.bounds.include(c.0 - r, c.1 - r); expected.bounds.include(c.0 + r, c.1 + r)
                    }
                case "arc":
                    expected.arcs += 1; expected.minSegments += 1
                    if let c = point("center"), let r = entity["radius"] as? Double {
                        let start = entity["startAngleDegrees"] as? Double ?? 0
                        let end = entity["endAngleDegrees"] as? Double ?? 360
                        StudioDXFReadback.includeArc(in: &expected.bounds, center: c, radius: r, startDegrees: start, endDegrees: end)
                    }
                case "rect":
                    expected.polylines += 1; expected.minSegments += 4
                    if let lo = point("min") { expected.bounds.include(lo.0, lo.1) }
                    if let hi = point("max") { expected.bounds.include(hi.0, hi.1) }
                case "ellipse":
                    expected.polylines += 1; expected.minSegments += 64
                    if let c = point("center"), let rx = entity["radiusX"] as? Double, let ry = entity["radiusY"] as? Double {
                        let rotation = entity["rotationRadians"] as? Double ?? 0
                        // Compare the exported 64 vertices, not the extrema
                        // of the unsampled analytical ellipse.
                        for i in 0..<64 {
                            let angle = Double(i) * 2 * Double.pi / 64
                            let x = rx * cos(angle), y = ry * sin(angle)
                            expected.bounds.include(c.0 + x * cos(rotation) - y * sin(rotation),
                                                    c.1 + x * sin(rotation) + y * cos(rotation))
                        }
                    }
                case "polygon":
                    guard let sides = entity["sides"] as? Int, (3...40_000).contains(sides),
                          let c = point("center"), let r = entity["radius"] as? Double else {
                        throw PersonalContentError.invalidProject
                    }
                    expected.polylines += 1; expected.minSegments += sides
                    let rotation = entity["rotationRadians"] as? Double ?? 0
                    for index in 0..<sides {
                        let angle = rotation + Double(index) * 2 * Double.pi / Double(sides)
                        expected.bounds.include(c.0 + r * cos(angle), c.1 + r * sin(angle))
                    }
                case "spline":
                    expected.polylines += 1; expected.hasTessellatedCurve = true
                    let fitPoints = (entity["points"] as? [[Double]] ?? []).filter { $0.count == 2 }
                    expected.minSegments += fitPoints.count >= 3
                        ? max(2, (entity["closed"] as? Bool ?? false) ? fitPoints.count * 16 : (fitPoints.count - 1) * 16)
                        : max(1, fitPoints.count - 1)
                    for pair in fitPoints { expected.bounds.include(pair[0], pair[1]) }
                default:
                    // Exact curves tessellate into a polyline of at least 2 segments.
                    if entity["exactCurve"] as? Bool == true {
                        expected.polylines += 1; expected.minSegments += 2; expected.hasTessellatedCurve = true
                    }
                }
            }
            guard let next = row["nextEntityOffset"] as? Int else { break }
            offset = next
        }
        return expected
    }
}

// MARK: - Independent ASCII DXF R12 read-back verifier

/// Strict, bounded read-back of the actual bytes written by `DXFKit` and
/// `CADDrawingService`. It parses group codes and geometric entities rather
/// than trusting the writer's in-memory return value.
nonisolated enum StudioDXFReadback {
    struct Report: Equatable, Sendable {
        var lineCount = 0, circleCount = 0, arcCount = 0, polylineCount = 0, textCount = 0
        var segmentCount = 0
        var bounds = StudioCADDelivery.RectBounds()
    }

    enum Issue: Error, LocalizedError {
        case malformed(String)
        var errorDescription: String? {
            switch self { case .malformed(let detail): return detail }
        }
    }

    static func includeArc(in bounds: inout StudioCADDelivery.RectBounds, center: (Double, Double),
                           radius: Double, startDegrees: Double, endDegrees: Double) {
        func add(_ degrees: Double) {
            let radians = degrees * .pi / 180
            bounds.include(center.0 + radius * cos(radians), center.1 + radius * sin(radians))
        }
        add(startDegrees)
        var sweep = (endDegrees - startDegrees).truncatingRemainder(dividingBy: 360)
        if sweep <= 0 { sweep += 360 }
        for quadrant in stride(from: 0.0, through: 360.0, by: 90.0) {
            var delta = (quadrant - startDegrees).truncatingRemainder(dividingBy: 360)
            if delta < 0 { delta += 360 }
            if delta <= sweep { add(startDegrees + delta) }
        }
        add(startDegrees + sweep)
    }

    static func verify(_ data: Data, strict: Bool = true) throws -> Report {
        guard !data.isEmpty, data.count <= 32 * 1_024 * 1_024,
              let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            throw Issue.malformed("DXF bytes are not readable text")
        }
        var rawLines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        // A terminal line break ends the EOF value, not a new group code.
        if rawLines.last == "", text.last?.isNewline == true { rawLines.removeLast() }
        guard rawLines.count % 2 == 0 else { throw Issue.malformed("DXF has a dangling group code") }
        var pairs: [(code: Int, value: String)] = []
        pairs.reserveCapacity(rawLines.count / 2)
        for index in stride(from: 0, to: rawLines.count, by: 2) {
            guard let code = Int(rawLines[index]), (-1...1071).contains(code) else {
                throw Issue.malformed("Invalid DXF group code at line \(index + 1)")
            }
            pairs.append((code, rawLines[index + 1]))
        }

        var report = Report()
        var section: String?
        var entity: String?
        var numbers: [Int: Double] = [:]
        var inPolyline = false
        var polylineClosed = false
        var polylinePoints: [(Double, Double)] = []
        var sawEntities = false
        var sawEOF = false

        func number(_ code: Int) throws -> Double? {
            guard let raw = numbers[code] else { return nil }
            guard raw.isFinite, abs(raw) <= 1e12 else { throw Issue.malformed("Non-finite or out-of-range DXF coordinate") }
            return raw
        }
        func point(_ xCode: Int, _ yCode: Int) throws -> (Double, Double)? {
            guard let x = try number(xCode), let y = try number(yCode) else { return nil }
            return (x, y)
        }
        func finish() throws {
            defer { entity = nil; numbers = [:] }
            guard section == "ENTITIES", let kind = entity else { return }
            switch kind {
            case "LINE":
                guard let a = try point(10, 20), let b = try point(11, 21) else {
                    if strict { throw Issue.malformed("LINE is missing endpoints") }
                    return
                }
                guard hypot(b.0 - a.0, b.1 - a.1) > 1e-9 else {
                    if strict { throw Issue.malformed("LINE has zero length") }
                    return
                }
                report.lineCount += 1; report.segmentCount += 1
                report.bounds.include(a.0, a.1); report.bounds.include(b.0, b.1)
            case "CIRCLE":
                guard let c = try point(10, 20), let r = try number(40), r > 1e-9 else {
                    if strict { throw Issue.malformed("CIRCLE is missing a positive radius or center") }
                    return
                }
                report.circleCount += 1; report.segmentCount += 1
                report.bounds.include(c.0 - r, c.1 - r); report.bounds.include(c.0 + r, c.1 + r)
            case "ARC":
                guard let c = try point(10, 20), let r = try number(40), r > 1e-9,
                      let start = try number(50), let end = try number(51) else {
                    if strict { throw Issue.malformed("ARC is missing radius or angles") }
                    return
                }
                var sweep = (end - start).truncatingRemainder(dividingBy: 360)
                if sweep <= 0 { sweep += 360 }
                guard sweep > 1e-7 else {
                    if strict { throw Issue.malformed("ARC has zero sweep") }
                    return
                }
                report.arcCount += 1; report.segmentCount += 1
                includeArc(in: &report.bounds, center: c, radius: r, startDegrees: start, endDegrees: end)
            case "VERTEX":
                guard inPolyline, let p = try point(10, 20) else {
                    throw Issue.malformed("VERTEX is outside a POLYLINE or missing coordinates")
                }
                polylinePoints.append(p)
            case "SEQEND":
                guard inPolyline, polylinePoints.count >= 2 else {
                    throw Issue.malformed("POLYLINE has fewer than two vertices")
                }
                report.polylineCount += 1
                let count = polylineClosed ? polylinePoints.count : polylinePoints.count - 1
                for index in 0..<count {
                    let a = polylinePoints[index], b = polylinePoints[(index + 1) % polylinePoints.count]
                    if hypot(b.0 - a.0, b.1 - a.1) > 1e-9 { report.segmentCount += 1 }
                    report.bounds.include(a.0, a.1)
                }
                if let last = polylinePoints.last { report.bounds.include(last.0, last.1) }
                inPolyline = false; polylinePoints = []; polylineClosed = false
            case "TEXT":
                guard let p = try point(10, 20), let height = try number(40), height > 0 else {
                    throw Issue.malformed("TEXT is missing position or height")
                }
                report.textCount += 1
                report.bounds.include(p.0, p.1)
            default:
                break
            }
        }

        for pair in pairs {
            if pair.code == 0 {
                try finish()
                switch pair.value {
                case "SECTION", "ENDSEC":
                    section = nil
                case "EOF":
                    sawEOF = true
                case "POLYLINE":
                    entity = "POLYLINE"; inPolyline = true; polylinePoints = []; polylineClosed = false
                default:
                    entity = pair.value
                }
                continue
            }
            if pair.code == 2, entity == nil {
                section = pair.value
                if pair.value == "ENTITIES" { sawEntities = true }
                continue
            }
            if entity == "POLYLINE", section == "ENTITIES", pair.code == 70 {
                guard let value = Double(pair.value), value.isFinite, abs(value) < 1e9 else {
                    throw Issue.malformed("Invalid POLYLINE flags")
                }
                polylineClosed = (Int(value) & 1) != 0
                continue
            }
            guard entity != nil else { continue }
            if [10, 11, 20, 21, 30, 31, 40, 50, 51].contains(pair.code) {
                guard let value = Double(pair.value), value.isFinite else {
                    throw Issue.malformed("Invalid numeric value for group \(pair.code)")
                }
                numbers[pair.code] = value
            }
        }
        try finish()
        guard sawEntities, sawEOF, !inPolyline, report.segmentCount > 0 else {
            throw Issue.malformed("DXF contains no complete ENTITIES section or no geometry")
        }
        return report
    }
}
#endif
